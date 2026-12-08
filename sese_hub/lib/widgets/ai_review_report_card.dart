import 'package:flutter/material.dart';

/// Displays the structured `aiReviewReport` and `verifiedBy` / `reviewedBy`
/// provenance written by the backend AI first-pass KYC verifier.
///
/// - In Verification Queues (`expandable: false`), renders the prominent
///   `AI Flagged for Review` badge, `humanReviewReasons` bullets, and per-check
///   status chips right above the document photos so admins can review in seconds.
/// - In Profile Modals (`expandable: true`), shows a compact provenance banner
///   (`Verified by: AI Auto-Verifier` vs `Human Admin`) with an expandable breakdown.
class AiReviewReportCard extends StatelessWidget {
  final Map<String, dynamic> data;
  final bool expandable;

  const AiReviewReportCard({
    super.key,
    required this.data,
    this.expandable = false,
  });

  static Map<String, dynamic>? extractReport(Map<String, dynamic> data) {
    final raw = data['aiReviewReport'];
    if (raw is Map) {
      return Map<String, dynamic>.from(raw);
    }
    return null;
  }

  static bool isAiAutoApproved(Map<String, dynamic> data) {
    final verifiedBy = (data['verifiedBy'] ?? data['reviewedBy'] ?? '')
        .toString()
        .trim()
        .toLowerCase();
    return verifiedBy == 'ai_auto_verifier' ||
        verifiedBy == 'ai_gemini_3_5_flash_lite' ||
        verifiedBy.startsWith('ai_');
  }

  static String reviewerDisplayLabel(Map<String, dynamic> data) {
    final raw = (data['verifiedBy'] ?? data['reviewedBy'] ?? '')
        .toString()
        .trim();
    if (raw.isEmpty) return 'Not yet reviewed';
    final lower = raw.toLowerCase();
    if (lower == 'ai_gemini_3_5_flash_lite') {
      return 'AI (gemini-3.5-flash-lite)';
    }
    if (lower == 'ai_auto_verifier' || lower.startsWith('ai_')) {
      return 'AI Auto-Verifier';
    }
    return 'Human Admin ($raw)';
  }

  @override
  Widget build(BuildContext context) {
    final report = extractReport(data);
    final isAiApproved = isAiAutoApproved(data);
    final reviewerLabel = reviewerDisplayLabel(data);

    if (report == null && !expandable) {
      return const SizedBox.shrink();
    }

    if (report == null && expandable) {
      final hasReviewer =
          (data['verifiedBy'] ?? data['reviewedBy'] ?? '').toString().trim().isNotEmpty;
      if (!hasReviewer) return const SizedBox.shrink();
      return Container(
        margin: const EdgeInsets.only(bottom: 12),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: const Color(0xFFF3F4F6),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: const Color(0xFFE5E7EB)),
        ),
        child: Row(
          children: [
            Icon(
              isAiApproved ? Icons.auto_awesome : Icons.verified_user_outlined,
              size: 18,
              color: isAiApproved ? const Color(0xFF059669) : const Color(0xFF2563EB),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                'Verified by: $reviewerLabel',
                style: const TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
      );
    }

    final status = (report!['status'] ?? '').toString().toLowerCase();
    final isEscalated = status == 'needs_human_review' ||
        (report['decision'] ?? '').toString().toUpperCase() ==
            'ESCALATE_TO_HUMAN';
    final confNum = report['overallConfidence'];
    final confPct = confNum is num ? (confNum.toDouble() * 100).round() : 0;
    final modelName = (report['model'] ?? 'gemini-3.5-flash-lite').toString();
    final directEscalation = (data['aiEscalationReason'] ?? '').toString().trim();
    final reasons = (report['humanReviewReasons'] is List)
        ? (report['humanReviewReasons'] as List)
            .map((e) => e.toString().trim())
            .where((e) => e.isNotEmpty)
            .toList()
        : <String>[];
    if (directEscalation.isNotEmpty && reasons.isEmpty) {
      reasons.add(directEscalation);
    }
    final checks = report['checks'] is Map
        ? Map<String, dynamic>.from(report['checks'] as Map)
        : <String, dynamic>{};

    final accentColor =
        isEscalated ? const Color(0xFFD97706) : const Color(0xFF059669);
    final bgColor =
        isEscalated ? const Color(0xFFFFFBEB) : const Color(0xFFECFDF5);
    final borderColor =
        isEscalated ? const Color(0xFFF59E0B) : const Color(0xFF10B981);

    final badgeTitle = isEscalated
        ? 'AI Flagged for Review'
        : 'AI Auto-Verified ($confPct%)';

    final detailsWidget = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (expandable) ...[
          Text(
            'Verified by: $reviewerLabel • Model: $modelName ($confPct% confidence)',
            style: const TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
              color: Color(0xFF374151),
            ),
          ),
          const SizedBox(height: 8),
        ],
        if (reasons.isNotEmpty) ...[
          const Text(
            'Human Review Reasons:',
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w700,
              color: Color(0xFF92400E),
            ),
          ),
          const SizedBox(height: 4),
          ...reasons.map(
            (r) => Padding(
              padding: const EdgeInsets.only(bottom: 3),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    '• ',
                    style: TextStyle(
                      fontWeight: FontWeight.bold,
                      color: Color(0xFFB45309),
                    ),
                  ),
                  Expanded(
                    child: Text(
                      r,
                      style: const TextStyle(
                        fontSize: 12,
                        color: Color(0xFF78350F),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 8),
        ],
        if (checks.isNotEmpty)
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              _checkChip('Face Match', checks['faceMatch']),
              _checkChip('Name Match', checks['nameMatch']),
              _checkChip('NIN / DOB', checks['dobAndNinMatch']),
              _checkChip('Plate / Vehicle', checks['vehicleAndPlateMatch']),
              _checkChip('Legibility', checks['documentLegibilityAndAuthenticity']),
              _checkChip('Expiry Date', checks['notExpired']),
            ],
          ),
      ],
    );

    if (expandable) {
      return Container(
        margin: const EdgeInsets.only(bottom: 12),
        decoration: BoxDecoration(
          color: bgColor,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: borderColor.withValues(alpha: 0.7)),
        ),
        child: Theme(
          data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
          child: ExpansionTile(
            tilePadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
            childrenPadding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
            leading: Icon(
              isEscalated ? Icons.auto_awesome_outlined : Icons.auto_awesome,
              color: accentColor,
              size: 20,
            ),
            title: Text(
              isAiApproved
                  ? 'AI Auto-Verifier ($confPct%)'
                  : '$badgeTitle • $reviewerLabel',
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w700,
                color: accentColor,
              ),
            ),
            subtitle: Text(
              isEscalated
                  ? '${reasons.length} item(s) flagged for human verification'
                  : 'Tap to inspect AI verification report',
              style: const TextStyle(fontSize: 11, color: Color(0xFF4B5563)),
            ),
            children: [detailsWidget],
          ),
        ),
      );
    }

    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: borderColor, width: 1.2),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                isEscalated ? Icons.warning_amber_rounded : Icons.auto_awesome,
                size: 18,
                color: accentColor,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  badgeTitle,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w800,
                    color: accentColor,
                  ),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: borderColor.withValues(alpha: 0.6)),
                ),
                child: Text(
                  '$confPct% conf • $modelName',
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w700,
                    color: accentColor,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          detailsWidget,
        ],
      ),
    );
  }

  Widget _checkChip(String label, dynamic rawCheck) {
    final map = rawCheck is Map
        ? Map<String, dynamic>.from(rawCheck)
        : <String, dynamic>{};
    final passed = map['passed'] == true;
    final conf = map['confidence'];
    final exp = (map['detectedExpiryDate'] ?? '').toString().trim();
    final suffix = exp.isNotEmpty
        ? ' ($exp)'
        : conf is num
            ? ' (${(conf.toDouble() * 100).round()}%)'
            : '';

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: passed
              ? const Color(0xFFA7F3D0)
              : const Color(0xFFFCD34D),
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            passed ? Icons.check_circle : Icons.error_outline,
            size: 13,
            color: passed
                ? const Color(0xFF059669)
                : const Color(0xFFD97706),
          ),
          const SizedBox(width: 4),
          Text(
            '$label$suffix',
            style: const TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              color: Color(0xFF1F2937),
            ),
          ),
        ],
      ),
    );
  }
}
