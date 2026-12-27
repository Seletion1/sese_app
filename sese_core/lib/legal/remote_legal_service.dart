import 'dart:async';
import 'dart:convert';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'legal_document_content.dart';

class RemoteLegalSection {
  final String heading;
  final List<String> paragraphs;

  const RemoteLegalSection({
    required this.heading,
    required this.paragraphs,
  });

  factory RemoteLegalSection.fromMap(Map<String, dynamic> map) {
    final rawParagraphs = map['paragraphs'];
    final paragraphs = rawParagraphs is List
        ? rawParagraphs.map((e) => e.toString()).where((e) => e.trim().isNotEmpty).toList()
        : const <String>[];
    return RemoteLegalSection(
      heading: (map['heading'] ?? '').toString().trim(),
      paragraphs: paragraphs,
    );
  }

  Map<String, dynamic> toMap() => {
        'heading': heading,
        'paragraphs': paragraphs,
      };
}

class RemoteLegalDocument {
  final String docId;
  final String product;
  final String version;
  final String effectiveDate;
  final String title;
  final String webUrl;
  final String summary;
  final List<RemoteLegalSection> sections;

  const RemoteLegalDocument({
    required this.docId,
    required this.product,
    required this.version,
    required this.effectiveDate,
    required this.title,
    required this.webUrl,
    required this.summary,
    required this.sections,
  });

  factory RemoteLegalDocument.fromMap(Map<String, dynamic> map) {
    final rawSections = map['sections'];
    final sections = rawSections is List
        ? rawSections
            .whereType<Map>()
            .map((e) => RemoteLegalSection.fromMap(Map<String, dynamic>.from(e)))
            .toList()
        : const <RemoteLegalSection>[];
    return RemoteLegalDocument(
      docId: (map['docId'] ?? '').toString(),
      product: (map['product'] ?? 'seseride').toString(),
      version: (map['version'] ?? LegalDocumentContent.documentVersion).toString(),
      effectiveDate: (map['effectiveDate'] ?? LegalDocumentContent.effectiveDate).toString(),
      title: (map['title'] ?? '').toString(),
      webUrl: (map['webUrl'] ?? 'https://sesetech.com/legal/seseride/terms').toString(),
      summary: (map['summary'] ?? '').toString(),
      sections: sections,
    );
  }

  Map<String, dynamic> toMap() => {
        'docId': docId,
        'product': product,
        'version': version,
        'effectiveDate': effectiveDate,
        'title': title,
        'webUrl': webUrl,
        'summary': summary,
        'sections': sections.map((s) => s.toMap()).toList(),
      };
}

/// Server-first, stale-while-revalidate legal document loader for SeseRide.
/// Fetches canonical zero-leak JSON from `https://sesetech.com/legal/seseride/`
/// with local `SharedPreferences` caching, manifest version checking, and a 10s timeout.
class RemoteLegalService {
  static const String _baseUrl = 'https://sesetech.com/legal';
  static const Duration _timeout = Duration(seconds: 10);

  static String _slugFor(LegalDocType type) {
    switch (type) {
      case LegalDocType.terms:
        return 'terms';
      case LegalDocType.privacy:
        return 'privacy';
      case LegalDocType.rules:
        return 'rules';
      case LegalDocType.accountDeletion:
        return 'account_deletion';
    }
  }

  static String webUrlFor(LegalDocType type) {
    switch (type) {
      case LegalDocType.terms:
        return 'https://sesetech.com/legal/seseride/terms';
      case LegalDocType.privacy:
        return 'https://sesetech.com/legal/seseride/privacy';
      case LegalDocType.rules:
        return 'https://sesetech.com/legal/seseride/rules';
      case LegalDocType.accountDeletion:
        return 'https://sesetech.com/legal/seseride/delete';
    }
  }

  static String _cacheKey(LegalDocType type) =>
      'sese_legal_cache_seseride_${_slugFor(type)}';

  static Future<RemoteLegalDocument?> loadCached(LegalDocType type) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_cacheKey(type));
      if (raw == null || raw.isEmpty) return null;
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        return RemoteLegalDocument.fromMap(decoded);
      }
    } catch (_) {}
    return null;
  }

  static Future<RemoteLegalDocument?> fetchLatest(
    LegalDocType type, {
    String? currentVersion,
    http.Client? client,
  }) async {
    final httpClient = client ?? http.Client();
    final shouldClose = client == null;
    try {
      final slug = _slugFor(type);
      final docId = 'seseride_$slug';

      // Lightweight version check via manifest.json first
      if (currentVersion != null && currentVersion.isNotEmpty) {
        try {
          final mResp = await httpClient
              .get(Uri.parse('$_baseUrl/manifest.json'))
              .timeout(_timeout);
          if (mResp.statusCode == 200) {
            final mJson = jsonDecode(mResp.body);
            if (mJson is Map<String, dynamic>) {
              final docs = mJson['documents'];
              if (docs is Map && docs[docId] is Map) {
                final remoteVer = (docs[docId]['version'] ?? '').toString();
                if (remoteVer.isNotEmpty && remoteVer == currentVersion) {
                  return null; // Already up to date
                }
              }
            }
          }
        } catch (_) {
          // Proceed to direct document fetch or fall back gracefully
        }
      }

      final resp = await httpClient
          .get(Uri.parse('$_baseUrl/seseride/$slug.json'))
          .timeout(_timeout);
      if (resp.statusCode != 200) return null;
      final decoded = jsonDecode(resp.body);
      if (decoded is! Map<String, dynamic>) return null;
      final doc = RemoteLegalDocument.fromMap(decoded);
      if (doc.sections.isEmpty) return null;

      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(_cacheKey(type), jsonEncode(doc.toMap()));
      } catch (_) {}
      return doc;
    } catch (_) {
      return null;
    } finally {
      if (shouldClose) httpClient.close();
    }
  }
}
