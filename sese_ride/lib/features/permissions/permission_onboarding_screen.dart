import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:sese_core/sese_core.dart';

import '../../widgets/map_provider.dart';
import '../sos/sos_button_layout_controller.dart';
import 'permission_item_model.dart';
import 'permission_onboarding_service.dart';

/// Pre-flight Permission Onboarding Screen (`PermissionOnboardingScreen`).
///
/// Presented immediately after role selection / auth, before entering the main
/// home shell, or modally via [showAsModal] / [FeaturePermissionService].
/// Renders role-specific interactive permission cards with friendly explanations,
/// live status badges, individual tap-to-grant / tap-to-open-settings actions,
/// and a bulk `Grant Permissions` action.
class PermissionOnboardingScreen extends StatefulWidget {
  final AppUser user;
  final UserRole role;
  final AuthRepository? auth;
  final VoidCallback onCompleted;

  /// Optional permission that triggered this modal via [FeaturePermissionService].
  /// When set, the screen will not auto-dismiss merely because mandatory
  /// permissions are already granted while [focusPermission] remains missing.
  final Permission? focusPermission;

  /// Whether the screen should automatically invoke [onCompleted] as soon as
  /// mandatory (or [focusPermission]) permissions are granted. Set to `false`
  /// when opened from Settings ("App Permissions") so users can review and
  /// grant optional permissions without the screen closing automatically.
  final bool autoCloseOnComplete;

  /// Presents the unified "Permissions Required" board as a full-screen modal
  /// route from any feature (e.g. Go Online, Recenter, Camera, Mic, Contacts,
  /// or Settings) so no fragmented single-permission popups are shown. Returns
  /// `true` if Precise Location is granted when the board closes.
  static Future<bool> showAsModal(
    BuildContext context, {
    required AppUser user,
    required UserRole role,
    Permission? focusPermission,
    bool autoCloseOnComplete = true,
  }) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        fullscreenDialog: true,
        builder: (ctx) => PermissionOnboardingScreen(
          user: user,
          role: role,
          focusPermission: focusPermission,
          autoCloseOnComplete: autoCloseOnComplete,
          onCompleted: () {
            if (Navigator.of(ctx).canPop()) {
              Navigator.of(ctx).pop();
            }
          },
        ),
      ),
    );
    return PermissionOnboardingService.refreshLocationStatus();
  }

  const PermissionOnboardingScreen({
    super.key,
    required this.user,
    required this.role,
    this.auth,
    required this.onCompleted,
    this.focusPermission,
    this.autoCloseOnComplete = true,
  });

  @override
  State<PermissionOnboardingScreen> createState() =>
      _PermissionOnboardingScreenState();
}

class _PermissionOnboardingScreenState extends State<PermissionOnboardingScreen>
    with WidgetsBindingObserver {
  late final List<PermissionItem> _bundleItems;
  Map<String, PermissionStatus> _statuses = {};
  bool _isLoading = true;
  bool _isRequesting = false;
  String? _activeItemId;

  static const Color _seseGold = AppColors.seseGold;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    SosButtonLayoutController.instance.setSuppressedForPermissionsBoard(true);
    _bundleItems = PermissionItem.bundleForRole(widget.role);
    _loadStatuses(showSpinner: true);
  }

  @override
  void dispose() {
    SosButtonLayoutController.instance.setSuppressedForPermissionsBoard(false);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  bool _isSettingsDialogShowing = false;
  bool _completedDispatched = false;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _loadStatuses(showSpinner: false);
    }
  }

  void _completeOnce() {
    if (_completedDispatched || !mounted) return;
    _completedDispatched = true;
    widget.onCompleted();
  }

  Future<void> _openSettingsWithGuide() async {
    if (!mounted) return;
    final cs = Theme.of(context).colorScheme;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          behavior: SnackBarBehavior.floating,
          backgroundColor: cs.inverseSurface,
          content: Text(
            'Tap Permissions → Location → Allow all the time.',
            style: TextStyle(color: cs.onInverseSurface),
          ),
          duration: const Duration(seconds: 4),
        ),
      );
    await PermissionOnboardingService.openSettings();
  }

  Future<void> _loadStatuses({bool showSpinner = false}) async {
    if (showSpinner && mounted) {
      setState(() => _isLoading = true);
    }
    final statuses =
        await PermissionOnboardingService.checkStatuses(_bundleItems);
    await PermissionOnboardingService.refreshLocationStatus();
    if (!mounted) return;

    // If Background Location was just granted in System Settings while a
    // guidance dialog was open, dismiss that dialog immediately so it never
    // flashes on Home.
    final bgGranted = _bundleItems.any(
      (i) => i.permission == Permission.locationAlways && _isGranted(statuses[i.id]),
    );
    if (bgGranted && _isSettingsDialogShowing) {
      _isSettingsDialogShowing = false;
      Navigator.of(context, rootNavigator: true).maybePop();
    }

    setState(() {
      _statuses = statuses;
      _isLoading = false;
    });

    if (widget.autoCloseOnComplete && _shouldAutoComplete) {
      await PermissionOnboardingService.setCompleted(
        userId: widget.user.uid,
        role: widget.role,
      );
      _completeOnce();
    }
  }

  bool _isGranted(PermissionStatus? status) {
    return PermissionOnboardingService.isGrantedStatus(status);
  }

  int get _totalCount => _bundleItems.length;

  int get _grantedCount =>
      _bundleItems.where((item) => _isGranted(_statuses[item.id])).length;

  bool get _areAllItemsGranted =>
      _bundleItems.isNotEmpty && _grantedCount == _totalCount;

  /// Only auto-navigate into the app once EVERY permission on the board is
  /// granted (`granted == total`). Partial grants (e.g. Precise Location alone)
  /// keep the user on this screen so they can grant the rest or explicitly
  /// choose "Skip for now" / "Proceed with limited features".
  bool get _shouldAutoComplete => _areAllItemsGranted;

  Future<bool> _confirmDisclosure(PermissionItem item) async {
    if (!mounted) return false;
    if (item.permission == Permission.locationAlways) {
      return ProminentLocationDisclosureDialog.show(
        context,
        userId: widget.user.uid,
      );
    }
    if (item.permission == Permission.contacts) {
      return ContactsDisclosureDialog.show(context);
    }
    return true;
  }

  Future<void> _handleCardTap(PermissionItem item) async {
    if (_isRequesting || _activeItemId != null) return;
    final currentStatus = _statuses[item.id];
    if (_isGranted(currentStatus)) return;

    setState(() => _activeItemId = item.id);
    try {
      // After the initial in-app Background Location prompt has already been
      // shown (or when Android requires Settings), go straight to System
      // Settings instead of looping the notice dialog.
      if (item.permission == Permission.locationAlways) {
        final alreadyPrompted =
            await PermissionOnboardingService.hasPromptedBackgroundLocationOnce();
        if (alreadyPrompted ||
            (currentStatus?.isPermanentlyDenied ?? false)) {
          await _openSettingsWithGuide();
          return;
        }
      }

      final resultStatus = await PermissionOnboardingService.requestOrOpenSettings(
        item,
        confirmDisclosure: _confirmDisclosure,
      );
      final refreshed =
          await PermissionOnboardingService.checkStatuses(_bundleItems);
      await PermissionOnboardingService.refreshLocationStatus();
      if (!mounted) return;
      setState(() {
        _statuses = refreshed;
        _activeItemId = null;
      });

      // On Android 11+, Background Location ("Allow all the time") may refuse
      // to show an in-app prompt and return denied silently — open System
      // Settings directly with the concise guide line (never leave a stale
      // dialog that could appear on Home after resume).
      final nowStatus = refreshed[item.id] ?? resultStatus;
      if (!_isGranted(nowStatus) &&
          item.permission == Permission.locationAlways &&
          !_completedDispatched) {
        await _openSettingsWithGuide();
        return;
      }

      if (widget.autoCloseOnComplete && _shouldAutoComplete) {
        await PermissionOnboardingService.setCompleted(
          userId: widget.user.uid,
          role: widget.role,
        );
        _completeOnce();
      }
    } finally {
      if (mounted && _activeItemId == item.id) {
        setState(() => _activeItemId = null);
      }
    }
  }

  Future<void> _handleGrantPermissions() async {
    if (_areAllItemsGranted) {
      await PermissionOnboardingService.setCompleted(
        userId: widget.user.uid,
        role: widget.role,
      );
      _completeOnce();
      return;
    }

    // If Background Location is the only remaining permission and has already
    // been requested once (or is permanently denied), open System Settings
    // directly instead of looping the Background Location Notice.
    final ungranted = _bundleItems
        .where((item) => !_isGranted(_statuses[item.id]))
        .toList();
    if (ungranted.length == 1 &&
        ungranted.first.permission == Permission.locationAlways) {
      final bgStatus = _statuses[ungranted.first.id];
      final alreadyPrompted =
          await PermissionOnboardingService.hasPromptedBackgroundLocationOnce();
      if (alreadyPrompted || (bgStatus?.isPermanentlyDenied ?? false)) {
        await _openSettingsWithGuide();
        return;
      }
    }

    setState(() => _isRequesting = true);

    final result = await PermissionOnboardingService.requestAllPermissions(
      _bundleItems,
      confirmDisclosure: _confirmDisclosure,
    );
    final refreshed =
        await PermissionOnboardingService.checkStatuses(_bundleItems);
    await PermissionOnboardingService.refreshLocationStatus();

    if (!mounted) return;

    final merged = {...result.statuses, ...refreshed};
    setState(() {
      _statuses = merged;
      _isRequesting = false;
    });

    if (widget.autoCloseOnComplete && _shouldAutoComplete) {
      await PermissionOnboardingService.setCompleted(
        userId: widget.user.uid,
        role: widget.role,
      );
      _completeOnce();
      return;
    }

    // If Background Location is still the only remaining ungranted item after
    // the OS prompt was declined/skipped, route straight to System Settings.
    final stillUngranted = _bundleItems
        .where((item) => !_isGranted(merged[item.id]))
        .toList();
    if (stillUngranted.length == 1 &&
        stillUngranted.first.permission == Permission.locationAlways &&
        !_completedDispatched) {
      await _openSettingsWithGuide();
    }
  }

  /// Displays a non-blocking confirmation bottom sheet when the user chooses
  /// to skip or proceed without granting all permissions.
  Future<void> _showProceedWithoutPermissionsConfirmation() async {
    final ungranted = _bundleItems
        .where((item) => !_isGranted(_statuses[item.id]))
        .toList();

    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;

    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (ctx) => Container(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(ctx).size.height * 0.85,
        ),
        padding: const EdgeInsets.fromLTRB(24, 20, 24, 24),
        decoration: BoxDecoration(
          color: isDark ? const Color(0xFF1E1E1E) : Colors.white,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
        ),
        child: SafeArea(
          top: false,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(
                child: Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: Colors.grey.withValues(alpha: 0.3),
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: Colors.amber.withValues(alpha: 0.15),
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(
                      Icons.warning_amber_rounded,
                      color: Colors.amber,
                      size: 28,
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          'Proceed with Limited Features?',
                          style: TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          'Some permissions are not yet enabled',
                          style: TextStyle(
                            fontSize: 12,
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'You can explore SeSe now without granting all permissions. However, the following features may be limited until enabled:',
                        style: theme.textTheme.bodyMedium?.copyWith(
                          height: 1.4,
                          color: theme.textTheme.bodyMedium?.color
                              ?.withValues(alpha: 0.8),
                        ),
                      ),
                      const SizedBox(height: 12),
                      ...ungranted.map((item) {
                        final effectDescription =
                            item.limitedFeatureNote ?? item.description;
                        return Padding(
                          padding: const EdgeInsets.only(bottom: 10),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Padding(
                                padding:
                                    const EdgeInsets.only(top: 2, right: 10),
                                child: Icon(
                                  item.icon,
                                  size: 18,
                                  color: _seseGold,
                                ),
                              ),
                              Expanded(
                                child: RichText(
                                  text: TextSpan(
                                    style: theme.textTheme.bodyMedium
                                        ?.copyWith(fontSize: 13),
                                    children: [
                                      TextSpan(
                                        text: '${item.title}: ',
                                        style: const TextStyle(
                                            fontWeight: FontWeight.bold),
                                      ),
                                      TextSpan(
                                        text: effectDescription,
                                        style: TextStyle(
                                          color: theme
                                              .textTheme.bodyMedium?.color
                                              ?.withValues(alpha: 0.75),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ],
                          ),
                        );
                      }),
                      const SizedBox(height: 6),
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: _seseGold.withValues(alpha: 0.08),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(
                            color: _seseGold.withValues(alpha: 0.2),
                          ),
                        ),
                        child: Row(
                          children: [
                            const Icon(Icons.info_outline_rounded,
                                size: 20, color: _seseGold),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                'You can tap any permission card above or enable these later in your device settings.',
                                style: theme.textTheme.bodySmall?.copyWith(
                                  fontSize: 12,
                                  height: 1.3,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      key: const Key('stay_and_grant_button'),
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(vertical: 14),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                      onPressed: () => Navigator.of(ctx).pop(),
                      child: const Text('Stay & Grant'),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: FilledButton(
                      key: const Key('confirm_proceed_without_permissions'),
                      style: FilledButton.styleFrom(
                        backgroundColor: _seseGold,
                        foregroundColor: Colors.black,
                        padding: const EdgeInsets.symmetric(vertical: 14),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                      onPressed: () {
                        PermissionOnboardingService.markSessionSkipped(
                          widget.user.uid,
                          widget.role,
                        );
                        Navigator.of(ctx).pop();
                        if (mounted) {
                          widget.onCompleted();
                        }
                      },
                      child: const Text(
                        'Continue Anyway',
                        style: TextStyle(fontWeight: FontWeight.bold),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  String get _roleSubtitle {
    if (widget.role == UserRole.driver) {
      return 'To receive instant ride and delivery offers, track routes live, and stay connected with customers, tap any permission below or grant them all at once.';
    }
    return 'To give you a seamless ride booking and delivery experience, tap any permission below to allow access or grant them all at once.';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final isTest = SeseUniversalMap.debugTileProviderOverride != null;

    return Scaffold(
      key: const Key('permission_onboarding_screen'),
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        actions: [
          if (widget.autoCloseOnComplete)
            TextButton(
              key: const Key('skip_permissions_button'),
              onPressed: _showProceedWithoutPermissionsConfirmation,
              child: Text(
                'Skip for now',
                style: TextStyle(
                  color: theme.colorScheme.onSurface.withValues(alpha: 0.7),
                  fontWeight: FontWeight.w600,
                  fontSize: 14,
                ),
              ),
            )
          else
            TextButton(
              key: const Key('close_permissions_button'),
              onPressed: widget.onCompleted,
              child: Text(
                'Done',
                style: TextStyle(
                  color: theme.colorScheme.onSurface.withValues(alpha: 0.8),
                  fontWeight: FontWeight.w600,
                  fontSize: 14,
                ),
              ),
            ),
          const SizedBox(width: 8),
        ],
      ),
      body: SafeArea(
        child: (_isLoading && !isTest)
            ? const Center(
                child: CircularProgressIndicator(color: _seseGold),
              )
            : Column(
                children: [
                  Expanded(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 20.0,
                        vertical: 24.0,
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          const SizedBox(height: 12),

                          // Header Icon Shield Badge
                          Container(
                            width: 80,
                            height: 80,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: _seseGold.withValues(alpha: 0.15),
                              border: Border.all(
                                color: _seseGold.withValues(alpha: 0.4),
                                width: 2,
                              ),
                              boxShadow: [
                                BoxShadow(
                                  color: _seseGold.withValues(alpha: 0.25),
                                  blurRadius: 16,
                                  spreadRadius: 2,
                                ),
                              ],
                            ),
                            child: const Icon(
                              Icons.verified_user_rounded,
                              size: 42,
                              color: _seseGold,
                            ),
                          ),

                          const SizedBox(height: 20),

                          Text(
                            'Permissions Required',
                            style: theme.textTheme.headlineSmall?.copyWith(
                              fontWeight: FontWeight.w800,
                              letterSpacing: -0.5,
                            ),
                            textAlign: TextAlign.center,
                          ),

                          const SizedBox(height: 10),

                          Text(
                            _roleSubtitle,
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: theme.textTheme.bodyMedium?.color
                                  ?.withValues(alpha: 0.75),
                              height: 1.4,
                            ),
                            textAlign: TextAlign.center,
                          ),

                          const SizedBox(height: 28),

                          // Interactive Cards List
                          ..._bundleItems.map((item) {
                            final status = _statuses[item.id];
                            final isGranted = _isGranted(status);
                            final isFocused = widget.focusPermission != null &&
                                item.permission == widget.focusPermission &&
                                !isGranted;

                            return Padding(
                              padding: const EdgeInsets.only(bottom: 14.0),
                              child: _PermissionExplanationCard(
                                item: item,
                                status: status,
                                isGranted: isGranted,
                                isBusy: _activeItemId == item.id,
                                isFocused: isFocused,
                                isDark: isDark,
                                onTap: () => _handleCardTap(item),
                              ),
                            );
                          }),
                        ],
                      ),
                    ),
                  ),

                  // Bottom Action Button
                  Container(
                    padding: const EdgeInsets.all(20.0),
                    decoration: BoxDecoration(
                      color: isDark ? const Color(0xFF1E1E1E) : Colors.white,
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withValues(alpha: 0.08),
                          blurRadius: 10,
                          offset: const Offset(0, -4),
                        ),
                      ],
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        SizedBox(
                          width: double.infinity,
                          height: 52,
                          child: ElevatedButton(
                            key: const Key('grant_permissions_button'),
                            style: ElevatedButton.styleFrom(
                              backgroundColor: _seseGold,
                              foregroundColor: Colors.black,
                              elevation: 2,
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(14),
                              ),
                            ),
                            onPressed:
                                _isRequesting ? null : _handleGrantPermissions,
                            child: _isRequesting
                                ? const SizedBox(
                                    width: 24,
                                    height: 24,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2.5,
                                      color: Colors.black,
                                    ),
                                  )
                                : Text(
                                    _areAllItemsGranted
                                        ? (widget.autoCloseOnComplete
                                            ? 'Continue ($_grantedCount/$_totalCount)'
                                            : 'Done ($_grantedCount/$_totalCount)')
                                        : 'Grant Permissions ($_grantedCount/$_totalCount)',
                                    style: const TextStyle(
                                      fontSize: 16,
                                      fontWeight: FontWeight.bold,
                                      letterSpacing: 0.2,
                                    ),
                                  ),
                          ),
                        ),
                        if (widget.autoCloseOnComplete &&
                            !_shouldAutoComplete) ...[
                          const SizedBox(height: 8),
                          TextButton(
                            key: const Key('proceed_without_all_button'),
                            onPressed:
                                _showProceedWithoutPermissionsConfirmation,
                            child: Text(
                              'Proceed with limited features',
                              style: TextStyle(
                                color: theme.textTheme.bodyMedium?.color
                                    ?.withValues(alpha: 0.7),
                                fontWeight: FontWeight.w600,
                                fontSize: 13,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
      ),
    );
  }
}

/// Interactive Explanation Card UI Component
class _PermissionExplanationCard extends StatelessWidget {
  final PermissionItem item;
  final PermissionStatus? status;
  final bool isGranted;
  final bool isBusy;
  final bool isFocused;
  final bool isDark;
  final VoidCallback onTap;

  static const Color _seseGold = AppColors.seseGold;

  const _PermissionExplanationCard({
    required this.item,
    required this.status,
    required this.isGranted,
    required this.isBusy,
    required this.isFocused,
    required this.isDark,
    required this.onTap,
  });

  bool get _opensSettingsDirectly {
    if (item.kind != PermissionKind.runtime) return true;
    return status == PermissionStatus.permanentlyDenied ||
        status == PermissionStatus.restricted;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cardBg = isDark ? const Color(0xFF252525) : Colors.white;
    final isPermanentlyDenied =
        status == PermissionStatus.permanentlyDenied ||
            status == PermissionStatus.restricted;

    final Color borderColor;
    if (isGranted) {
      borderColor = Colors.green.withValues(alpha: 0.4);
    } else if (isFocused) {
      borderColor = _seseGold;
    } else if (isPermanentlyDenied) {
      borderColor = Colors.orange.withValues(alpha: 0.55);
    } else {
      borderColor = _seseGold.withValues(alpha: 0.35);
    }

    final String badgeLabel;
    final IconData badgeIcon;
    final Color badgeBg;
    final Color badgeFg;

    if (isGranted) {
      badgeLabel = 'Granted';
      badgeIcon = Icons.check_circle_rounded;
      badgeBg = Colors.green.withValues(alpha: 0.15);
      badgeFg = Colors.green.shade600;
    } else if (isPermanentlyDenied) {
      badgeLabel = 'Settings';
      badgeIcon = Icons.settings_rounded;
      badgeBg = Colors.orange.withValues(alpha: 0.18);
      badgeFg = isDark ? Colors.orangeAccent : Colors.orange.shade900;
    } else if (item.isMandatory) {
      badgeLabel = 'Required';
      badgeIcon = Icons.info_outline_rounded;
      badgeBg = _seseGold.withValues(alpha: 0.15);
      badgeFg = isDark ? _seseGold : Colors.amber.shade900;
    } else {
      badgeLabel = 'Optional';
      badgeIcon = Icons.tune_rounded;
      badgeBg = _seseGold.withValues(alpha: 0.12);
      badgeFg = isDark ? _seseGold : Colors.amber.shade900;
    }

    return Container(
      decoration: BoxDecoration(
        color: cardBg,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: borderColor,
          width: isFocused ? 2.0 : 1.5,
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: isDark ? 0.25 : 0.04),
            blurRadius: 8,
            offset: const Offset(0, 3),
          ),
        ],
      ),
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(16),
        child: InkWell(
          key: Key('permission_card_${item.id}'),
          borderRadius: BorderRadius.circular(16),
          onTap: isGranted ? null : onTap,
          child: Padding(
            padding: const EdgeInsets.all(16.0),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Icon Avatar Container
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: isGranted
                        ? Colors.green.withValues(alpha: 0.15)
                        : _seseGold.withValues(alpha: 0.15),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Icon(
                    item.icon,
                    size: 26,
                    color: isGranted ? Colors.green.shade600 : _seseGold,
                  ),
                ),

                const SizedBox(width: 14),

                // Title & Friendly Explanation Text
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Expanded(
                            child: Text(
                              item.title,
                              style: theme.textTheme.titleMedium?.copyWith(
                                fontWeight: FontWeight.bold,
                                fontSize: 15,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),

                          // Status Badge
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 4,
                            ),
                            decoration: BoxDecoration(
                              color: badgeBg,
                              borderRadius: BorderRadius.circular(20),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  badgeIcon,
                                  size: 14,
                                  color: badgeFg,
                                ),
                                const SizedBox(width: 4),
                                Text(
                                  badgeLabel,
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.bold,
                                    color: badgeFg,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),

                      const SizedBox(height: 6),

                      Text(
                        item.description,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          fontSize: 13,
                          color: theme.textTheme.bodyMedium?.color
                              ?.withValues(alpha: 0.7),
                          height: 1.35,
                        ),
                      ),

                      if (!isGranted) ...[
                        const SizedBox(height: 10),
                        Row(
                          children: [
                            if (isBusy) ...[
                              const SizedBox(
                                width: 13,
                                height: 13,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: _seseGold,
                                ),
                              ),
                              const SizedBox(width: 6),
                              Text(
                                'Opening...',
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  color: isDark
                                      ? _seseGold
                                      : Colors.amber.shade900,
                                ),
                              ),
                            ] else ...[
                              Icon(
                                _opensSettingsDirectly
                                    ? Icons.settings_outlined
                                    : Icons.touch_app_rounded,
                                size: 14,
                                color: isDark
                                    ? _seseGold
                                    : Colors.amber.shade900,
                              ),
                              const SizedBox(width: 5),
                              Expanded(
                                child: Text(
                                  _opensSettingsDirectly
                                      ? 'Tap to open system settings'
                                      : 'Tap to allow access',
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: isDark
                                        ? _seseGold
                                        : Colors.amber.shade900,
                                  ),
                                ),
                              ),
                              Icon(
                                Icons.chevron_right_rounded,
                                size: 18,
                                color: isDark
                                    ? _seseGold
                                    : Colors.amber.shade900,
                              ),
                            ],
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
