import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/remote_keys_service.dart';

/// Intent used to swallow Copy and Cut keyboard shortcuts on locked API key
/// fields so raw or partially entered credentials can never be copied out.
class _BlockClipboardCopyIntent extends Intent {
  const _BlockClipboardCopyIntent();
}

/// Controller that enforces strict write-only API key display in SeseHub.
///
/// Once a key is saved (or seeded from backend configuration):
/// - The raw cleartext key is **immediately discarded** and never stored in
///   [textController] or widget state.
/// - When obscured (default, eye closed): displays [obscuredDots] (`••••••••••••`).
/// - When eye visibility is toggled ON (`👁`): displays **only** the strict
///   First-4 / Last-4 masked preview (`abcd••••••••wxyz`), confirming which
///   credential is active without ever revealing or allowing copy of the full key.
/// - When an admin enters/pastes a replacement key, [isEditingNewKey] becomes
///   `true` (`obscureText` stays active on the input while a First-4 / Last-4
///   preview helper confirms the pasted prefix/suffix), and [pendingNewKey]
///   exposes the new value for saving before [markSaved] re-locks it.
class LockedApiKeyController extends ChangeNotifier {
  static const String obscuredDots = '••••••••••••';

  final TextEditingController textController = TextEditingController();

  String _savedMaskedPreview = '';
  bool _isConfigured = false;
  bool _isEditingNewKey = false;
  bool _obscure = true;
  bool _syncing = false;

  LockedApiKeyController({String? initialRawOrMasked, bool configured = false}) {
    textController.addListener(_handleTextChanged);
    if ((initialRawOrMasked ?? '').trim().isNotEmpty || configured) {
      seedSaved(rawOrMasked: initialRawOrMasked, configured: configured);
    }
  }

  /// True when either a saved key is active on the backend or a non-empty
  /// replacement key is currently being entered.
  bool get isConfigured =>
      _isEditingNewKey ? textController.text.trim().isNotEmpty : _isConfigured;

  /// True when a saved key exists on the backend (even if currently replacing).
  bool get hasSavedKey => _isConfigured;

  /// True when the admin is actively typing/pasting a replacement key.
  bool get isEditingNewKey => _isEditingNewKey;

  /// Current eye-toggle state (`true` = plain dots, `false` = First-4/Last-4).
  bool get obscure => _obscure;

  /// Strict First-4 / Last-4 preview of the saved key (e.g. `re_A••••••••9xYz`).
  String get savedMaskedPreview => _savedMaskedPreview;

  /// Probe string safe for status badge classification (never full cleartext
  /// for saved keys).
  String get statusProbeText => _isEditingNewKey
      ? RemoteKeysConfig.maskFirst4Last4(textController.text.trim())
      : _savedMaskedPreview;

  /// Returns the new key to persist if edited by the admin, or `null` if the
  /// existing saved key was left untouched (preventing masked dots from ever
  /// overwriting real credentials in Firestore).
  String? get pendingNewKey =>
      _isEditingNewKey ? textController.text.trim() : null;

  /// Resolves the effective value when saving a full config object where
  /// untouched fields should retain [fallbackSaved].
  String resolveValue({String fallbackSaved = ''}) {
    if (_isEditingNewKey) {
      return textController.text.trim();
    }
    return fallbackSaved;
  }

  /// Seeds or refreshes the controller from a saved key or masked preview.
  /// Any raw credential passed in [rawOrMasked] is immediately masked to
  /// `first4••••••••last4` and discarded.
  void seedSaved({String? rawOrMasked, bool? configured}) {
    final trimmed = (rawOrMasked ?? '').trim();
    final masked = trimmed == obscuredDots
        ? ''
        : RemoteKeysConfig.maskFirst4Last4(trimmed);
    _savedMaskedPreview = masked;
    _isConfigured =
        (configured == true) || masked.isNotEmpty || trimmed == obscuredDots;
    _isEditingNewKey = false;
    _obscure = true;
    _syncDisplay();
    notifyListeners();
  }

  /// Locks a newly saved key into First-4 / Last-4 preview mode and purges
  /// the cleartext input from [textController].
  void markSaved(String savedRawOrMasked) {
    final trimmed = savedRawOrMasked.trim();
    seedSaved(
      rawOrMasked: trimmed,
      configured: trimmed.isNotEmpty,
    );
  }

  /// Toggles between plain dots (`••••••••••••`) and strict First-4 / Last-4
  /// preview (`abcd••••••••wxyz`).
  void toggleObscure() => setObscure(!_obscure);

  /// Explicitly sets the obscure state (useful for section-wide Show/Hide toggles).
  void setObscure(bool value) {
    if (_obscure == value) return;
    _obscure = value;
    _syncDisplay();
    notifyListeners();
  }

  /// Clears the masked preview to enter a new replacement key.
  void startReplace() {
    _isEditingNewKey = true;
    _obscure = true;
    _syncing = true;
    textController.clear();
    _syncing = false;
    notifyListeners();
  }

  /// Cancels replacement entry and restores the locked saved key preview.
  void cancelReplace() {
    if (!_isEditingNewKey) return;
    _isEditingNewKey = false;
    _obscure = true;
    _syncDisplay();
    notifyListeners();
  }

  void _syncDisplay() {
    if (_isEditingNewKey) return;
    _syncing = true;
    final target = !_isConfigured
        ? ''
        : (_obscure
            ? obscuredDots
            : (_savedMaskedPreview.isNotEmpty
                ? _savedMaskedPreview
                : obscuredDots));
    textController.value = TextEditingValue(
      text: target,
      selection: TextSelection.collapsed(offset: target.length),
    );
    _syncing = false;
  }

  void _handleTextChanged() {
    if (_syncing) return;
    final current = textController.text;

    if (!_isEditingNewKey && _isConfigured) {
      final displayedMask = _obscure
          ? obscuredDots
          : (_savedMaskedPreview.isNotEmpty
              ? _savedMaskedPreview
              : obscuredDots);

      if (current == displayedMask) return;

      // 1. Full replacement (e.g. Select-All + Paste or WidgetTester.enterText)
      if (!current.contains('•')) {
        _isEditingNewKey = true;
        notifyListeners();
        return;
      }

      // 2. Backspace / deletion on the masked display -> clear cleanly for new input
      if (current.length < displayedMask.length) {
        _isEditingNewKey = true;
        _syncing = true;
        textController.clear();
        _syncing = false;
        notifyListeners();
        return;
      }

      // 3. Pasted or typed characters appended/prepended onto the masked display
      var extracted = current;
      if (extracted.startsWith(displayedMask)) {
        extracted = extracted.substring(displayedMask.length);
      } else if (extracted.endsWith(displayedMask)) {
        extracted =
            extracted.substring(0, extracted.length - displayedMask.length);
      } else {
        extracted = extracted.replaceAll('•', '');
      }
      _isEditingNewKey = true;
      _syncing = true;
      textController.value = TextEditingValue(
        text: extracted,
        selection: TextSelection.collapsed(offset: extracted.length),
      );
      _syncing = false;
      notifyListeners();
      return;
    }

    if (!_isEditingNewKey && !_isConfigured && current.isNotEmpty) {
      _isEditingNewKey = true;
    }

    notifyListeners();
  }

  @override
  void dispose() {
    textController.removeListener(_handleTextChanged);
    textController.dispose();
    super.dispose();
  }
}

/// Reusable locked API key input widget for SeseHub configuration screens.
///
/// Security guarantees:
/// 1. Saved keys NEVER exist in cleartext in the text field — toggling the eye
///    icon (`👁`) switches strictly between plain dots (`••••••••••••`) and
///    First-4 / Last-4 (`abcd••••••••wxyz`).
/// 2. Even while typing/pasting a brand-new unsaved key, the text field stays
///    obscured when hidden, and toggling the eye icon shows only the live
///    First-4 / Last-4 preview (`Preview: abcd••••••••wxyz`) rather than raw
///    cleartext.
/// 3. Copy and Cut are stripped from both keyboard shortcuts (`Ctrl/Cmd+C`,
///    `Ctrl/Cmd+X`) and the selection context menu, while Paste remains enabled.
class LockedApiKeyField extends StatelessWidget {
  final LockedApiKeyController lockController;
  final String? labelText;
  final String? hintText;
  final String? helperText;
  final int? helperMaxLines;
  final Widget? prefixIcon;
  final bool filled;
  final Color? fillColor;
  final InputBorder? border;
  final bool isDense;
  final ValueChanged<String>? onChanged;

  const LockedApiKeyField({
    super.key,
    required this.lockController,
    this.labelText,
    this.hintText,
    this.helperText,
    this.helperMaxLines = 2,
    this.prefixIcon,
    this.filled = false,
    this.fillColor,
    this.border,
    this.isDense = false,
    this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: lockController,
      builder: (context, _) {
        final isEditing = lockController.isEditingNewKey;
        final isConfigured = lockController.hasSavedKey;
        final obscure = lockController.obscure;
        final typedDraft = lockController.textController.text.trim();

        // While typing a new key, keep the field obscured at all times so full
        // raw keys are never rendered on screen; if the admin toggles the eye
        // icon while typing, show the First-4/Last-4 confirmation in helperText.
        final fieldObscureText = isEditing ? true : false;

        String? effectiveHelper = helperText;
        if (isEditing && !obscure && typedDraft.isNotEmpty) {
          final liveMask = RemoteKeysConfig.maskFirst4Last4(typedDraft);
          effectiveHelper =
              'New key preview: $liveMask (save to lock into vault)';
        } else if (!isEditing && isConfigured && !obscure) {
          effectiveHelper =
              'Active key (First-4 / Last-4 only — full key is locked)';
        }

        return Shortcuts(
          shortcuts: const <ShortcutActivator, Intent>{
            SingleActivator(LogicalKeyboardKey.keyC, control: true):
                _BlockClipboardCopyIntent(),
            SingleActivator(LogicalKeyboardKey.keyC, meta: true):
                _BlockClipboardCopyIntent(),
            SingleActivator(LogicalKeyboardKey.keyX, control: true):
                _BlockClipboardCopyIntent(),
            SingleActivator(LogicalKeyboardKey.keyX, meta: true):
                _BlockClipboardCopyIntent(),
          },
          child: Actions(
            actions: <Type, Action<Intent>>{
              _BlockClipboardCopyIntent: CallbackAction<_BlockClipboardCopyIntent>(
                onInvoke: (_) => null,
              ),
            },
            child: TextFormField(
              controller: lockController.textController,
              obscureText: fieldObscureText,
              enableSuggestions: false,
              autocorrect: false,
              onChanged: onChanged,
              contextMenuBuilder: (ctx, editableTextState) {
                final safeItems = editableTextState.contextMenuButtonItems
                    .where(
                      (item) =>
                          item.type != ContextMenuButtonType.copy &&
                          item.type != ContextMenuButtonType.cut,
                    )
                    .toList();
                return AdaptiveTextSelectionToolbar.buttonItems(
                  anchors: editableTextState.contextMenuAnchors,
                  buttonItems: safeItems,
                );
              },
              decoration: InputDecoration(
                labelText: labelText,
                hintText: hintText,
                helperText: effectiveHelper,
                helperMaxLines: helperMaxLines,
                prefixIcon: prefixIcon,
                filled: filled,
                fillColor: fillColor,
                isDense: isDense,
                border: border ?? const OutlineInputBorder(),
                suffixIcon: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (!isEditing && isConfigured)
                      IconButton(
                        tooltip: 'Replace key',
                        icon: const Icon(Icons.edit_outlined, size: 19),
                        onPressed: () {
                          lockController.startReplace();
                          onChanged?.call('');
                        },
                      )
                    else if (isEditing && isConfigured)
                      IconButton(
                        tooltip: 'Cancel change',
                        icon: const Icon(Icons.undo_rounded, size: 19),
                        onPressed: () {
                          lockController.cancelReplace();
                          onChanged?.call('');
                        },
                      ),
                    IconButton(
                      tooltip: obscure
                          ? 'Show First-4 / Last-4 preview'
                          : 'Hide key preview',
                      icon: Icon(
                        obscure ? Icons.visibility_off : Icons.visibility,
                      ),
                      onPressed: lockController.toggleObscure,
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
