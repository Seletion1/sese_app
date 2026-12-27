import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';
import '../legal/legal_document_content.dart';
import '../legal/remote_legal_service.dart';
import 'sese_web_view_widget.dart';

/// Reusable Legal Content Viewing Widget / Screen / Modal for SeseRide.
/// Uses stale-while-revalidate caching from `https://sesetech.com/legal/seseride/`
/// with a 10s timeout, flat borderless sectioned layout, and offline fallback.
class LegalDocumentViewer extends StatefulWidget {
  final LegalDocType type;
  final String? customUrl;
  final VoidCallback? onDeleteAccount;

  const LegalDocumentViewer({
    super.key,
    required this.type,
    this.customUrl,
    this.onDeleteAccount,
  });

  static Future<void> show(
    BuildContext context,
    LegalDocType type, {
    String? customUrl,
    VoidCallback? onDeleteAccount,
  }) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) => FractionallySizedBox(
        heightFactor: 0.92,
        child: LegalDocumentViewer(
          type: type,
          customUrl: customUrl,
          onDeleteAccount: onDeleteAccount,
        ),
      ),
    );
  }

  static Future<void> showTerms(BuildContext context, {String? customUrl}) =>
      show(context, LegalDocType.terms, customUrl: customUrl);

  static Future<void> showPrivacy(BuildContext context, {String? customUrl}) =>
      show(context, LegalDocType.privacy, customUrl: customUrl);

  static Future<void> showRules(BuildContext context, {String? customUrl}) =>
      show(context, LegalDocType.rules, customUrl: customUrl);

  static Future<void> showAccountDeletion(
    BuildContext context, {
    String? customUrl,
    VoidCallback? onDeleteAccount,
  }) =>
      show(
        context,
        LegalDocType.accountDeletion,
        customUrl: customUrl,
        onDeleteAccount: onDeleteAccount,
      );

  @override
  State<LegalDocumentViewer> createState() => _LegalDocumentViewerState();
}

class _LegalDocumentViewerState extends State<LegalDocumentViewer> {
  RemoteLegalDocument? _remoteDoc;

  @override
  void initState() {
    super.initState();
    if (widget.customUrl == null || widget.customUrl!.isEmpty) {
      _hydrateLegalDocument();
    }
  }

  Future<void> _hydrateLegalDocument() async {
    final cached = await RemoteLegalService.loadCached(widget.type);
    if (mounted && cached != null) {
      setState(() => _remoteDoc = cached);
    }
    final latest = await RemoteLegalService.fetchLatest(
      widget.type,
      currentVersion: cached?.version,
    );
    if (mounted && latest != null) {
      setState(() => _remoteDoc = latest);
    }
  }

  Future<void> _openOnWeb() async {
    final url = _remoteDoc?.webUrl ?? RemoteLegalService.webUrlFor(widget.type);
    final uri = Uri.tryParse(url);
    if (uri != null) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
  }

  @override
  Widget build(BuildContext context) {
    final fallbackTitle = LegalDocumentContent.titleFor(widget.type);
    final title = _remoteDoc?.title.isNotEmpty == true ? _remoteDoc!.title : fallbackTitle;
    final theme = Theme.of(context);
    final cs = theme.colorScheme;

    if (widget.customUrl != null && widget.customUrl!.isNotEmpty) {
      return SeseWebViewWidget(
        initialUrl: widget.customUrl!,
        appBarTitle: fallbackTitle,
        onGoBack: () => Navigator.of(context).maybePop(),
      );
    }

    final versionLabel = _remoteDoc != null
        ? 'v${_remoteDoc!.version} • Effective ${_remoteDoc!.effectiveDate}'
        : 'v${LegalDocumentContent.documentVersion} • Effective ${LegalDocumentContent.effectiveDate}';

    return Scaffold(
      backgroundColor: cs.surface,
      appBar: AppBar(
        title: Text(
          fallbackTitle,
          style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 18),
        ),
        centerTitle: true,
        leading: IconButton(
          key: const Key('legal_viewer_close_btn'),
          icon: const Icon(Icons.close_rounded),
          tooltip: 'Close',
          onPressed: () => Navigator.of(context).maybePop(),
        ),
        actions: [
          TextButton.icon(
            onPressed: _openOnWeb,
            icon: const Icon(Icons.open_in_new_rounded, size: 16),
            label: const Text('Web'),
          ),
        ],
        elevation: 0,
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 32),
          children: [
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: cs.primaryContainer.withValues(alpha: 0.35),
                borderRadius: BorderRadius.circular(14),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        widget.type == LegalDocType.terms
                            ? Icons.description_outlined
                            : (widget.type == LegalDocType.privacy
                                ? Icons.privacy_tip_outlined
                                : (widget.type == LegalDocType.rules
                                    ? Icons.gavel_outlined
                                    : Icons.person_remove_outlined)),
                        color: cs.primary,
                        size: 20,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Official SESE Technology LTD Compliance Document',
                          style: theme.textTheme.labelLarge?.copyWith(
                            fontWeight: FontWeight.w800,
                            color: cs.onSurface,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    versionLabel,
                    style: theme.textTheme.bodySmall?.copyWith(
                      fontWeight: FontWeight.w700,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                  if (_remoteDoc != null && _remoteDoc!.summary.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Text(
                      _remoteDoc!.summary,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 16),
            if (_remoteDoc != null && _remoteDoc!.sections.isNotEmpty) ...[
              ..._remoteDoc!.sections.asMap().entries.map((entry) {
                final idx = entry.key;
                final sec = entry.value;
                return Container(
                  margin: const EdgeInsets.only(bottom: 10),
                  decoration: BoxDecoration(
                    color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: Theme(
                    data: theme.copyWith(dividerColor: Colors.transparent),
                    child: ExpansionTile(
                      initiallyExpanded: idx == 0,
                      tilePadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
                      childrenPadding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
                      title: Text(
                        sec.heading,
                        style: theme.textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w800,
                          color: cs.onSurface,
                        ),
                      ),
                      children: sec.paragraphs
                          .map(
                            (p) => Padding(
                              padding: const EdgeInsets.only(bottom: 8),
                              child: Align(
                                alignment: Alignment.centerLeft,
                                child: SelectableText(
                                  p,
                                  style: theme.textTheme.bodyMedium?.copyWith(
                                    height: 1.55,
                                    color: cs.onSurface,
                                  ),
                                ),
                              ),
                            ),
                          )
                          .toList(),
                    ),
                  ),
                );
              }),
            ] else ...[
              SelectableText(
                LegalDocumentContent.contentFor(widget.type),
                style: theme.textTheme.bodyMedium?.copyWith(
                  height: 1.6,
                  color: cs.onSurface,
                ),
              ),
            ],
            if (widget.type == LegalDocType.accountDeletion &&
                widget.onDeleteAccount != null) ...[
              const SizedBox(height: 20),
              InkWell(
                key: const Key('legal_viewer_delete_account_btn'),
                onTap: () {
                  Navigator.of(context).pop();
                  widget.onDeleteAccount?.call();
                },
                borderRadius: BorderRadius.circular(14),
                child: Container(
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: cs.errorContainer.withValues(alpha: 0.55),
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.delete_outline_rounded, color: cs.error),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Delete Account',
                              style: theme.textTheme.titleSmall?.copyWith(
                                fontWeight: FontWeight.w800,
                                color: cs.error,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              'Re-authenticate and confirm permanent account erasure.',
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: cs.onErrorContainer,
                              ),
                            ),
                          ],
                        ),
                      ),
                      Icon(Icons.chevron_right_rounded, color: cs.error),
                    ],
                  ),
                ),
              ),
            ],
            const SizedBox(height: 14),
            Center(
              child: TextButton.icon(
                onPressed: _openOnWeb,
                icon: const Icon(Icons.public_rounded, size: 16),
                label: Text('Open $title on sesetech.com'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
