import 'field_review_status.dart';
import 'vehicle_category.dart';
import 'package:sese_core/utils/safe_json.dart';

/// Represents a vehicle registered in a driver's fleet under
/// `/drivers/{driverId}/vehicles/{vehicleId}`.
class VehicleModel {
  final String id;
  final String driverId;
  final VehicleCategory category;
  final RideTier? tier; // Non-null for Car / Sedan passenger ride-hailing
  final String make;
  final String model;
  final int year;
  final String licensePlate;
  final String color;
  final Map<String, String> documents; // documentType -> url / identifier
  final Map<String, DateTime> documentExpiries; // documentKey -> expiryDate
  final VehicleVerificationStatus verificationStatus;
  final VehicleLifecycleStatus lifecycleStatus;
  final bool isActiveSelected;
  final bool isDeletionRequested;
  final String? rejectionReason;
  final String? verificationReasonCode;
  final String? aiEscalationReason;
  final String? aiReviewSummary;
  final double? aiConfidence;
  final Map<String, FieldReviewStatus> fieldReviewStatus;
  final DateTime createdAt;
  final DateTime updatedAt;

  const VehicleModel({
    required this.id,
    required this.driverId,
    required this.category,
    this.tier,
    required this.make,
    required this.model,
    required this.year,
    required this.licensePlate,
    required this.color,
    this.documents = const {},
    this.documentExpiries = const {},
    this.verificationStatus = VehicleVerificationStatus.pending,
    this.lifecycleStatus = VehicleLifecycleStatus.active,
    this.isActiveSelected = false,
    this.isDeletionRequested = false,
    this.rejectionReason,
    this.verificationReasonCode,
    this.aiEscalationReason,
    this.aiReviewSummary,
    this.aiConfidence,
    this.fieldReviewStatus = const {},
    required this.createdAt,
    required this.updatedAt,
  });

  /// Strict Verification Guard: A vehicle must be APPROVED/VERIFIED before it
  /// can ever receive orders or be selected to go online.
  bool get isApproved =>
      verificationStatus == VehicleVerificationStatus.approved;

  /// Returns true when this vehicle has been rejected by operations/hub.
  bool get isRejected =>
      verificationStatus == VehicleVerificationStatus.rejected;

  /// Localized verification feedback for `en-US`, `en-GB`, and `fr-FR`.
  static String localizedVerificationMessage(
    String? reasonCode, {
    String? fallback,
    String languageCode = 'en',
  }) {
    final code = (reasonCode ?? '').trim().toLowerCase();
    final isFr = languageCode.toLowerCase().startsWith('fr');
    switch (code) {
      case 'plate_mismatch':
        return isFr
            ? 'Le numéro de plaque sur la photo ne correspond pas à la plaque saisie.'
            : 'Plate number on photo does not match entered plate.';
      case 'identity_mismatch':
        return isFr
            ? 'Le nom, la date de naissance ou le numéro de pièce ne correspond pas à votre document.'
            : 'Name, date of birth, or ID number does not match your ID.';
      case 'selfie_mismatch':
        return isFr
            ? 'Le selfie ne correspond pas à la photo de votre pièce d’identité.'
            : 'Selfie does not match ID photo.';
      case 'unreadable_image':
        return isFr
            ? 'La photo est floue, coupée ou illisible — veuillez la reprendre dans un endroit bien éclairé.'
            : 'Photo is blurry, cropped, or unreadable — please retake in good light.';
      case 'duplicate_identifier':
        return isFr
            ? 'Cette pièce d’identité, ce numéro de téléphone ou cette plaque est déjà enregistré.'
            : 'This ID, phone number, or plate number is already registered.';
      case 'vehicle_category_mismatch':
        return isFr
            ? 'La photo du véhicule ne correspond pas à la catégorie sélectionnée.'
            : 'Uploaded vehicle photo does not match the selected vehicle category.';
      case 'manual_review':
        return isFr
            ? 'En cours de vérification manuelle par l’équipe SeSe Hub.'
            : 'Under manual review by SeSe Hub verification team.';
      case 'approved':
        return isFr
            ? 'Vérifié automatiquement.'
            : 'Verified automatically.';
      default:
        final clean = (fallback ?? '').trim();
        if (clean.isNotEmpty) return clean;
        return isFr
            ? 'Vérification en attente.'
            : 'Pending verification.';
    }
  }

  /// User friendly vehicle summary, e.g. "2018 Toyota Corolla (ABC-123-XY)"
  String get displayTitle =>
      '$year $make $model ($licensePlate)';

  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'driverId': driverId,
      'category': category.name,
      'tier': tier?.name,
      'make': make,
      'model': model,
      'year': year,
      'licensePlate': licensePlate,
      'color': color,
      'documents': documents,
      if (documentExpiries.isNotEmpty)
        'documentExpiries': documentExpiries
            .map((k, v) => MapEntry(k, v.toIso8601String())),
      'verificationStatus': verificationStatus.toDbString(),
      'lifecycleStatus': lifecycleStatus.toDbString(),
      'isActiveSelected': isActiveSelected,
      'is_deletion_requested': isDeletionRequested,
      if (rejectionReason != null) 'rejectionReason': rejectionReason,
      if (verificationReasonCode != null)
        'verificationReasonCode': verificationReasonCode,
      if (aiEscalationReason != null) 'aiEscalationReason': aiEscalationReason,
      if (aiReviewSummary != null) 'aiReviewSummary': aiReviewSummary,
      if (fieldReviewStatus.isNotEmpty)
        'fieldReviewStatus':
            fieldReviewStatus.map((k, v) => MapEntry(k, v.toMap())),
      'createdAt': createdAt.toIso8601String(),
      'updatedAt': updatedAt.toIso8601String(),
    };
  }

  factory VehicleModel.fromMap(Map<String, dynamic> map, {String? id}) {
    final cat = VehicleCategory.fromString(map['category'] ?? 'car');
    RideTier? rideTier;
    if (map['tier'] != null) {
      rideTier = RideTier.fromString(map['tier']);
    }

    final docsRaw = map['documents'] is Map ? Map<String, dynamic>.from(map['documents'] as Map) : <String, dynamic>{};
    final docs = docsRaw.map((k, v) => MapEntry(k, v.toString()));

    final expiriesRaw = map['documentExpiries'] is Map
        ? Map<String, dynamic>.from(map['documentExpiries'] as Map)
        : <String, dynamic>{};
    final expiries = <String, DateTime>{};
    for (final entry in expiriesRaw.entries) {
      final parsed = _parseOptionalDateTime(entry.value);
      if (parsed != null) {
        expiries[entry.key] = parsed;
      }
    }

    // Legacy approval aliases written by sese_hub (`isVerified`, `status`):
    // an explicit admin approval flag upgrades the canonical status so old
    // and new clients agree. Never downgrades (spec: approvals stick).
    var verificationStatus = VehicleVerificationStatus.fromString(
      map['verificationStatus'] ?? 'PENDING',
    );
    if (map['isVerified'] == true) {
      verificationStatus = VehicleVerificationStatus.approved;
    }

    return VehicleModel(
      id: id ?? map['id'] ?? '',
      driverId: map['driverId'] ?? '',
      category: cat,
      tier: rideTier,
      make: map['make'] ?? '',
      model: map['model'] ?? '',
      year: safeNum(map['year'])?.toInt() ?? 2015,
      licensePlate: map['licensePlate'] ?? '',
      color: map['color'] ?? '',
      documents: docs,
      documentExpiries: expiries,
      verificationStatus: verificationStatus,
      lifecycleStatus: VehicleLifecycleStatus.fromString(
        map['lifecycleStatus'] ?? 'ACTIVE',
      ),
      isActiveSelected: map['isActiveSelected'] == true,
      isDeletionRequested: map['is_deletion_requested'] == true,
      rejectionReason: map['rejectionReason']?.toString(),
      verificationReasonCode: map['verificationReasonCode']?.toString(),
      aiEscalationReason: map['aiEscalationReason']?.toString(),
      aiReviewSummary: map['aiReviewSummary']?.toString(),
      aiConfidence: map['aiReviewReport'] is Map
          ? safeNum((map['aiReviewReport'] as Map)['overallConfidence'])
              ?.toDouble()
          : null,
      fieldReviewStatus: () {
        final raw = map['fieldReviewStatus'];
        if (raw is Map) {
          return Map.fromEntries(
            raw.entries
                .whereType<MapEntry<String, dynamic>>()
                .where((e) => e.value is Map)
                .map((e) => MapEntry(
                      e.key,
                      FieldReviewStatus.fromMap(
                          Map<String, dynamic>.from(e.value as Map)),
                    )),
          );
        }
        return const <String, FieldReviewStatus>{};
      }(),
      createdAt: _parseDateTime(map['createdAt']),
      updatedAt: _parseDateTime(map['updatedAt']),
    );
  }

  static DateTime? _parseOptionalDateTime(dynamic value) {
    if (value == null) return null;
    if (value is DateTime) return value;
    if (value is int) return DateTime.fromMillisecondsSinceEpoch(value);
    if (value is String) return DateTime.tryParse(value);
    try {
      final dynamic dyn = value;
      return dyn.toDate() as DateTime;
    } catch (_) {}
    return null;
  }

  static DateTime _parseDateTime(dynamic value) =>
      _parseOptionalDateTime(value) ?? DateTime.now();

  VehicleModel copyWith({
    String? id,
    String? driverId,
    VehicleCategory? category,
    RideTier? tier,
    String? make,
    String? model,
    int? year,
    String? licensePlate,
    String? color,
    Map<String, String>? documents,
    Map<String, DateTime>? documentExpiries,
    VehicleVerificationStatus? verificationStatus,
    VehicleLifecycleStatus? lifecycleStatus,
    bool? isActiveSelected,
    bool? isDeletionRequested,
    String? rejectionReason,
    String? verificationReasonCode,
    String? aiEscalationReason,
    String? aiReviewSummary,
    double? aiConfidence,
    Map<String, FieldReviewStatus>? fieldReviewStatus,
    DateTime? createdAt,
    DateTime? updatedAt,
  }) {
    return VehicleModel(
      id: id ?? this.id,
      driverId: driverId ?? this.driverId,
      category: category ?? this.category,
      tier: tier ?? this.tier,
      make: make ?? this.make,
      model: model ?? this.model,
      year: year ?? this.year,
      licensePlate: licensePlate ?? this.licensePlate,
      color: color ?? this.color,
      documents: documents ?? this.documents,
      documentExpiries: documentExpiries ?? this.documentExpiries,
      verificationStatus: verificationStatus ?? this.verificationStatus,
      lifecycleStatus: lifecycleStatus ?? this.lifecycleStatus,
      isActiveSelected: isActiveSelected ?? this.isActiveSelected,
      isDeletionRequested: isDeletionRequested ?? this.isDeletionRequested,
      rejectionReason: rejectionReason ?? this.rejectionReason,
      verificationReasonCode:
          verificationReasonCode ?? this.verificationReasonCode,
      aiEscalationReason: aiEscalationReason ?? this.aiEscalationReason,
      aiReviewSummary: aiReviewSummary ?? this.aiReviewSummary,
      aiConfidence: aiConfidence ?? this.aiConfidence,
      fieldReviewStatus: fieldReviewStatus ?? this.fieldReviewStatus,
      createdAt: createdAt ?? this.createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }
}
