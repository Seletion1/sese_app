import 'package:flutter/material.dart';
import '../legal/legal_document_content.dart';
import 'sese_web_view_widget.dart';

/// Reusable Legal Content Viewing Widget / Screen / Modal for SESE Ecosystem.
class LegalDocumentViewer extends StatelessWidget {
  final LegalDocType type;
  final String? customUrl;
  final VoidCallback? onDeleteAccount;

  const LegalDocumentViewer({
    super.key,
    required this.type,
    this.customUrl,
    this.onDeleteAccount,
  });

  /// Opens the Legal Document modal sheet or full screen viewer.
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
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) => FractionallySizedBox(
        heightFactor: 0.9,
        child: LegalDocumentViewer(
          type: type,
          customUrl: customUrl,
          onDeleteAccount: onDeleteAccount,
        ),
      ),
    );
  }

  /// Helper shortcut for Terms of Use.
  static Future<void> showTerms(BuildContext context, {String? customUrl}) =>
      show(context, LegalDocType.terms, customUrl: customUrl);

  /// Helper shortcut for Privacy Policy.
  static Future<void> showPrivacy(BuildContext context, {String? customUrl}) =>
      show(context, LegalDocType.privacy, customUrl: customUrl);

  /// Helper shortcut for Rules & Regulations (Safety & Community Guidelines).
  static Future<void> showRules(BuildContext context, {String? customUrl}) =>
      show(context, LegalDocType.rules, customUrl: customUrl);

  /// Helper shortcut for Account Deletion policy & request instructions.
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
  Widget build(BuildContext context) {
    final title = LegalDocumentContent.titleFor(type);
    final text = LegalDocumentContent.contentFor(type);
    final theme = Theme.of(context);

    if (customUrl != null && customUrl!.isNotEmpty) {
      return SeseWebViewWidget(
        initialUrl: customUrl!,
        appBarTitle: title,
        onGoBack: () => Navigator.of(context).maybePop(),
      );
    }

    return Scaffold(
      appBar: AppBar(
        title: Text(
          title,
          style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 18),
        ),
        centerTitle: true,
        leading: IconButton(
          key: const Key('legal_viewer_close_btn'),
          icon: const Icon(Icons.close),
          tooltip: 'Close',
          onPressed: () => Navigator.of(context).maybePop(),
        ),
        elevation: 0.5,
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(20.0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: theme.primaryColor.withAlpha(20),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: theme.primaryColor.withAlpha(60),
                  ),
                ),
                child: Row(
                  children: [
                    Icon(
                      type == LegalDocType.terms
                          ? Icons.description_outlined
                          : (type == LegalDocType.privacy
                              ? Icons.privacy_tip_outlined
                              : (type == LegalDocType.rules
                                  ? Icons.gavel_outlined
                                  : Icons.person_remove_outlined)),
                      color: theme.primaryColor,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        'Official SESE Technology LTD Compliance Document',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: theme.primaryColor,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
              SelectableText(
                text,
                style: theme.textTheme.bodyMedium?.copyWith(
                  height: 1.6,
                  fontSize: 14,
                ),
              ),
              if (onDeleteAccount != null) ...[
                const SizedBox(height: 12),
                Card(
                  margin: EdgeInsets.zero,
                  elevation: 0,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                    side: BorderSide(color: Colors.red.shade300),
                  ),
                  color: Colors.red.shade50.withAlpha(120),
                  child: ListTile(
                    key: const Key('legal_delete_account_btn'),
                    leading: Icon(Icons.delete_forever_outlined,
                        color: Colors.red.shade700),
                    title: Text(
                      'Delete Account',
                      style: TextStyle(
                        color: Colors.red.shade700,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    subtitle: const Text(
                      'Re-authenticate and confirm permanent account erasure.',
                      style: TextStyle(fontSize: 12),
                    ),
                    trailing: Icon(Icons.chevron_right,
                        color: Colors.red.shade700),
                    onTap: () {
                      Navigator.of(context).pop();
                      onDeleteAccount!();
                    },
                  ),
                ),
              ],
              const SizedBox(height: 32),
            ],
          ),
        ),
      ),
    );
  }
}
