import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:sese_core/sese_core.dart';
import '../../core/services/user_session_state_service.dart';
import '../auth/login_page.dart';
import '../driver/presentation/driver_dashboard_screen.dart';
import '../driver/presentation/driver_fleet_screen.dart';
import '../driver/presentation/driver_profile_screen.dart';
import '../driver/services/driver_fleet_service.dart';
import '../settings/screens/settings_screen.dart';
import '../referral/referral_hub_screen.dart';
import '../family/family_profile_screen.dart';
import '../sos/sos_button_layout_controller.dart';
import '../sos/sos_shield_button.dart';
import '../support/support_chat_screen.dart';
import '../trips/presentation/customer_trips_screen.dart';
import '../trips/presentation/live_trip_screen.dart';
import '../trips/services/trip_service.dart';
import '../driver/presentation/earnings_screen.dart';
import '../driver/presentation/sese_credits_screen.dart';

/// Role-gated container strictly for Driver users, scoped to the driver's
/// real authenticated UID.
///
/// Hosts a 4-item [BottomNavigationBar] (Menu | Home | Trips | Help)
/// with an [IndexedStack] so each tab keeps its state (notably the Driver Map
/// / Go Online view) when switching tabs.
class DriverHomeShell extends StatefulWidget {
  final AppUser user;
  final AuthRepository auth;
  final TripRepository? tripRepository;

  const DriverHomeShell({
    super.key,
    required this.user,
    required this.auth,
    this.tripRepository,
  });

  @override
  State<DriverHomeShell> createState() => _DriverHomeShellState();
}

class _DriverHomeShellState extends State<DriverHomeShell>
    with WidgetsBindingObserver {
  /// Default active tab: Home (center item).
  int _currentIndex = 1;

  /// Timestamp of the last back press on the Home tab for 2-second double-tap exit.
  DateTime? _lastBackPressTime;

  static const Color _selectedColor = AppColors.seseGold;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _currentIndex = UserSessionStateService.instance.getSavedTabSync(
      widget.user.uid,
      UserRole.driver,
      defaultIndex: _homeIndex,
      maxIndex: 3,
    );
    _tabHistory
      ..clear()
      ..add(_homeIndex);
    if (_currentIndex != _homeIndex) {
      _tabHistory.add(_currentIndex);
    }
    // Base user-topic push (verification + announcements). The driver
    // topic is additionally subscribed on go-online (dashboard).
    // ignore: discarded_futures
    PushNotificationService.subscribe('user_${widget.user.uid}');
    SosButtonLayoutController.instance.bindShellUser(
      widget.user,
      role: 'driver',
    );
    // Ensure phoneNormalized is synced for Family Profile & SOS Firestore rules.
    // ignore: discarded_futures
    FamilyProfileService().syncUserPhoneAndClaimLinks(
      uid: widget.user.uid,
      fullName: widget.user.fullName,
      rawPhone: widget.user.phoneNumber,
    );
    // Device token for targeted broadcasts (admin inbox + urgent alerts).
    // ignore: discarded_futures
    PushNotificationService.registerToken(
      uid: widget.user.uid,
      isDriver: true,
      country: CountryDetectionService.instance.currentCountryCode,
    );
    // Ensure session & call listener stay bound even if Login -> AuthScreen bypassed _AuthGate.
    unawaited(
      UserSessionStateService.instance.bindActiveUser(widget.user.uid).then((_) {
        return CallServiceManager.instance.initialize(
          currentUserId: widget.user.uid,
          displayName: widget.user.fullName,
          avatarUrl: widget.user.photoUrl,
        );
      }),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        MandatoryLegalAcceptanceDialog.checkAndShow(
          context,
          userId: widget.user.uid,
          userRole: 'driver',
        );
        unawaited(_maybeRestoreSavedRoute());
      }
    });
  }

  Future<void> _maybeRestoreSavedRoute() async {
    final pending = UserSessionStateService.instance
        .getPendingRestoreRouteSync(widget.user.uid);
    if (pending == null || !mounted) return;
    if (pending.route == 'live_trip' && pending.tripId != null) {
      await UserSessionStateService.instance.clearRoute(widget.user.uid);
      if (!mounted) return;
      await Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => LiveTripScreen(
            tripId: pending.tripId!,
            repository: widget.tripRepository ?? FirestoreTripRepository(),
          ),
        ),
      );
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden) {
      unawaited(
        UserSessionStateService.instance.saveTab(
          widget.user.uid,
          UserRole.driver,
          _currentIndex,
        ),
      );
    }
  }

  @override
  void dispose() {
    SosButtonLayoutController.instance.unbindShellUser(widget.user.uid);
    WidgetsBinding.instance.removeObserver(this);
    // ignore: discarded_futures
    PushNotificationService.unsubscribe('user_${widget.user.uid}');
    super.dispose();
  }

  /// Home tab index — the only tab where system back exits the app.
  static const int _homeIndex = 1;

  /// Navigation stack tracking visited tabs rooted at [_homeIndex].
  final List<int> _tabHistory = [_homeIndex];

  void _onTabTapped(int index) {
    if (index == _currentIndex) return;
    setState(() {
      _currentIndex = index;
      if (index == _homeIndex) {
        _tabHistory.clear();
        _tabHistory.add(_homeIndex);
      } else {
        _tabHistory.remove(index);
        _tabHistory.add(index);
      }
    });
    unawaited(
      UserSessionStateService.instance.saveTab(
        widget.user.uid,
        UserRole.driver,
        index,
      ),
    );
  }

  void _handlePopInvoked(bool didPop) {
    if (didPop) return;

    // 1. From Sub-tabs (Menu: 0, Trips: 2, Help: 3): step back one at a time until Home tab (1)
    if (_currentIndex != _homeIndex || _tabHistory.length > 1) {
      setState(() {
        if (_tabHistory.isNotEmpty && _tabHistory.last == _currentIndex) {
          _tabHistory.removeLast();
        }
        _currentIndex = _tabHistory.isNotEmpty ? _tabHistory.last : _homeIndex;
        if (_tabHistory.isEmpty) {
          _tabHistory.add(_homeIndex);
        }
      });
      return;
    }

    // 2. From Home tab: Require double-tap within 2 seconds to exit
    final now = DateTime.now();
    if (_lastBackPressTime == null ||
        now.difference(_lastBackPressTime!) > const Duration(seconds: 2)) {
      _lastBackPressTime = now;
      ScaffoldMessenger.of(context).removeCurrentSnackBar();
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Press back again to exit'),
          duration: Duration(seconds: 2),
        ),
      );
      return;
    }

    // Second press within 2s window: exit app cleanly via SystemNavigator
    SystemNavigator.pop();
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) => _handlePopInvoked(didPop),
      child: Scaffold(
        body: SafeArea(
          top: true,
          bottom: false,
          child: Column(
            children: [
              ActiveSosTopBanner(user: widget.user),
              Expanded(
                child: Stack(
                  children: [
                    IndexedStack(
                      index: _currentIndex,
                      children: [
                        _MenuTab(
                          user: widget.user,
                          auth: widget.auth,
                          onGoTrips: () => _onTabTapped(2),
                          onGoHelp: () => _onTabTapped(3),
                          onBackToHome: () => _handlePopInvoked(false),
                        ),
                        DriverDashboardScreen(
                          fleetService: DriverFleetService(),
                          user: widget.user,
                          driverId: widget.user.uid,
                          isHomeTabActive: _currentIndex == 1,
                          onSignOut: () async {
                            await UserSessionStateService.instance
                                .performInteractiveSignOut(
                              userId: widget.user.uid,
                              unmountAuthenticatedUi: () {
                                if (mounted) {
                                  Navigator.of(context, rootNavigator: true)
                                      .pushAndRemoveUntil(
                                    MaterialPageRoute(
                                      builder: (_) => LoginPage(auth: widget.auth),
                                    ),
                                    (route) => false,
                                  );
                                }
                              },
                              authSignOut: () => widget.auth.signOut(),
                            );
                          },
                        ),
                        _TripsTab(
                          user: widget.user,
                          tripRepository: widget.tripRepository,
                          onBack: () => _handlePopInvoked(false),
                        ),
                        _HelpTab(
                          user: widget.user,
                          onBack: () => _handlePopInvoked(false),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        // Full-screen menu hub: hide the bottom bar while the Menu view
        // (index 0) is active; every menu tile routes to another tab, which
        // restores the bar.
        bottomNavigationBar: _currentIndex == 0 ? null : Builder(
          builder: (context) {
            // Single source of truth is AppTheme.bottomNavigationBarTheme
            // (light/dark variants follow Theme brightness). The shell only
            // reads it — never hardcodes bar colors — so the bar can never
            // get stuck dark in light mode (or vice versa) again.
            final barTheme = Theme.of(context).bottomNavigationBarTheme;
            final isDark = Theme.of(context).brightness == Brightness.dark;
            final barBg =
                barTheme.backgroundColor ?? Theme.of(context).cardColor;
            return Container(
              decoration: BoxDecoration(
                color: barBg,
                boxShadow: [
                  BoxShadow(
                    color: isDark ? Colors.black54 : Colors.black.withValues(alpha: 0.08),
                    blurRadius: 8,
                    offset: const Offset(0, -2),
                  ),
                ],
              ),
              child: BottomNavigationBar(
                type: barTheme.type ?? BottomNavigationBarType.fixed,
                currentIndex: _currentIndex,
                onTap: _onTabTapped,
                selectedItemColor:
                    barTheme.selectedItemColor ?? _selectedColor,
                unselectedItemColor: barTheme.unselectedItemColor,
                backgroundColor: barBg,
                elevation: 0,
                selectedFontSize: 12,
                unselectedFontSize: 12,
                items: const [
                  BottomNavigationBarItem(
                    icon: Icon(Icons.menu),
                    activeIcon: Icon(Icons.menu),
                    label: 'Menu',
                    tooltip: 'Menu',
                  ),
                  BottomNavigationBarItem(
                    icon: Icon(Icons.home_outlined),
                    activeIcon: Icon(Icons.home_rounded),
                    label: 'Home',
                    tooltip: 'Home',
                  ),
                  BottomNavigationBarItem(
                    icon: Icon(Icons.history),
                    activeIcon: Icon(Icons.history),
                    label: 'Trips',
                    tooltip: 'Trips',
                  ),
                  BottomNavigationBarItem(
                    icon: Icon(Icons.help_outline),
                    activeIcon: Icon(Icons.support_agent),
                    label: 'Help',
                    tooltip: 'Help',
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}



/// Menu / drawer tab: account actions and navigation shortcuts.
class _MenuTab extends StatelessWidget {
  final AppUser user;
  final AuthRepository auth;

  /// Switches the shell's BottomNavigationBar to the Trips tab (index 3).
  final VoidCallback onGoTrips;

  /// Switches the shell's BottomNavigationBar to the Help tab (index 4).
  final VoidCallback onGoHelp;

  /// Navigates back towards Home within the shell hierarchy.
  final VoidCallback? onBackToHome;

  const _MenuTab({
    required this.user,
    required this.auth,
    required this.onGoTrips,
    required this.onGoHelp,
    this.onBackToHome,
  });

  @override
  Widget build(BuildContext context) {
    // Strict menu order (top → bottom): Profile header, Wallet, Earnings,
    // Trips History, Support, Settings (#6, very bottom).
    // Go Online lives on the Home tab; Fleet, Theme, App Mode switching,
    // Sign Out, and Delete Account live in Settings — the menu stays a
    // launcher, not a junk drawer.
    //
    // The Menu tab hides the shell bottom bar (index 0 → null), so the list
    // owns the full viewport: always-scrollable physics plus bottom padding
    // that includes the system gesture inset, keeping the last tile clear
    // of the edge on tall and short screens alike.
    return Scaffold(
      appBar: SeseAppBar(
        title: 'Menu',
        automaticallyImplyLeading: false,
        leading: onBackToHome != null
            ? IconButton(
                icon: const Icon(Icons.arrow_back),
                tooltip: 'Back to Home',
                onPressed: onBackToHome,
              )
            : null,
      ),
      body: SafeArea(
        top: false,
        bottom: false,
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
          padding: EdgeInsets.fromLTRB(
            16,
            12,
            16,
            32 + MediaQuery.viewPaddingOf(context).bottom,
          ),
          children: [
          Builder(
            builder: (cardContext) => Card(
              child: InkWell(
                key: const Key('menu_profile_card'),
                borderRadius: BorderRadius.circular(12),
                onTap: () => Navigator.of(cardContext).push(
                  MaterialPageRoute(
                    builder: (_) => DriverProfileScreen(user: user),
                  ),
                ),
                child: ListTile(
                  leading: UserAvatar(
                    userId: user.uid,
                    displayName: user.fullName,
                    photoUrl: user.photoUrl,
                  ),
                  title:
                      Text(user.fullName.isEmpty ? 'Driver' : user.fullName),
                  subtitle: Text(user.email),
                  trailing: const Icon(Icons.chevron_right,
                      color: AppColors.seseGold),
                ),
              ),
            ),
          ),
          const SizedBox(height: 8),
          SettingsTile(
            tileKey: const Key('menu_sese_credits_tile'),
            tooltipId: 'menu_sese_credits',
            userId: user.uid,
            leading: const Icon(Icons.confirmation_number_outlined,
                color: AppColors.seseGold),
            title: 'Sese Credits',
            infoDescription:
                'Top up service credits and view commission settlements.',
            trailing: const Icon(Icons.chevron_right, color: AppColors.seseGold),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute(builder: (_) => SeseCreditsScreen(user: user)),
            ),
          ),
          SettingsTile(
            tileKey: const Key('menu_earnings_tile'),
            tooltipId: 'menu_earnings',
            userId: user.uid,
            leading: const Icon(Icons.bar_chart_outlined,
                color: AppColors.seseGold),
            title: 'Earnings',
            infoDescription:
                'View daily, weekly, and monthly trip earnings and platform commissions.',
            trailing: const Icon(Icons.chevron_right, color: AppColors.seseGold),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute(builder: (_) => EarningsScreen(user: user)),
            ),
          ),
          SettingsTile(
            tileKey: const Key('menu_manage_fleet_tile'),
            tooltipId: 'menu_manage_fleet',
            userId: user.uid,
            leading: Icon(Icons.directions_car_filled_outlined,
                color: Theme.of(context).colorScheme.primary),
            title: 'Manage Fleet',
            infoDescription:
                'View registered vehicles, track verification status, and add new vehicles to your fleet.',
            trailing: Icon(Icons.chevron_right,
                color: Theme.of(context).colorScheme.primary),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute(
                builder: (_) => DriverFleetScreen(
                  fleetService: DriverFleetService(),
                  driverId: user.uid,
                ),
              ),
            ),
          ),
          SettingsTile(
            tileKey: const Key('menu_referral_tile'),
            tooltipId: 'menu_referral',
            userId: user.uid,
            leading: const Icon(Icons.card_giftcard_outlined,
                color: AppColors.seseGold),
            title: 'Refer & Earn',
            infoDescription:
                'Invite friends & drivers to earn 1% referral credits on completed trips.',
            trailing: const Icon(Icons.chevron_right, color: AppColors.seseGold),
            onTap: () => Navigator.of(context).push(MaterialPageRoute(
              builder: (_) => ReferralHubScreen(user: user),
            )),
          ),
          StreamBuilder<int>(
            stream: FamilyProfileService().streamPendingActionCount(
              uid: user.uid,
              phoneNormalized:
                  AgeVerificationRules.normalizePhone(user.phoneNumber),
            ),
            builder: (ctx, badgeSnap) {
              final pendingCount = badgeSnap.data ?? 0;
              return SettingsTile(
                tileKey: const Key('driver_menu_family_profile_tile'),
                tooltipId: 'menu_family_profile',
                userId: user.uid,
                leading: const Icon(Icons.family_restroom_outlined,
                    color: AppColors.seseGold),
                title: 'Family Profile',
                infoDescription:
                    'Confirm parent/guardian links and view your linked family.',
                trailing: pendingCount > 0
                    ? Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 8, vertical: 2),
                            decoration: BoxDecoration(
                              color: Colors.red,
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: Text(
                              '$pendingCount',
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 12,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          const Icon(Icons.chevron_right,
                              color: AppColors.seseGold),
                        ],
                      )
                    : const Icon(Icons.chevron_right, color: AppColors.seseGold),
                onTap: () => Navigator.of(context).push(MaterialPageRoute(
                  builder: (_) => FamilyProfileScreen(user: user),
                )),
              );
            },
          ),
          SettingsTile(
            tileKey: const Key('menu_trips_history_tile'),
            tooltipId: 'menu_trips_history',
            userId: user.uid,
            leading: const Icon(Icons.history, color: AppColors.seseGold),
            title: 'Trips History',
            infoDescription: 'Active trips and ride history.',
            trailing: const Icon(Icons.chevron_right, color: AppColors.seseGold),
            onTap: onGoTrips,
          ),
          SettingsTile(
            tileKey: const Key('menu_support_tile'),
            tooltipId: 'menu_support',
            userId: user.uid,
            leading: const Icon(Icons.help_outline, color: AppColors.seseGold),
            title: 'Support',
            infoDescription: '24/7 driver support, safety assistance, and FAQs.',
            trailing: const Icon(Icons.chevron_right, color: AppColors.seseGold),
            onTap: onGoHelp,
          ),
          SettingsTile(
            tileKey: const Key('menu_settings_tile'),
            tooltipId: 'menu_settings',
            userId: user.uid,
            leading: const Icon(Icons.settings_outlined, color: AppColors.seseGold),
            title: 'Settings',
            infoDescription:
                'Order sound, auto online schedule, theme, phone privacy, and account.',
            trailing: const Icon(Icons.chevron_right, color: AppColors.seseGold),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute(
                builder: (_) => SettingsScreen(user: user, auth: auth, isDriver: true),
              ),
            ),
          ),
          const SizedBox(height: 16),
        ],
        ),
      ),
    );
  }
}

/// Ride History & Active Trips view.
class _TripsTab extends StatelessWidget {
  final AppUser user;
  final TripRepository? tripRepository;
  final VoidCallback? onBack;

  const _TripsTab({
    required this.user,
    this.tripRepository,
    this.onBack,
  });

  @override
  Widget build(BuildContext context) {
    return CustomerTripsScreen(
      customerId: user.uid,
      isDriver: true,
      tripRepository: tripRepository,
      onBack: onBack,
    );
  }
}

/// Driver Support & FAQ view.
class _HelpTab extends StatelessWidget {
  final AppUser user;
  final VoidCallback? onBack;

  const _HelpTab({
    required this.user,
    this.onBack,
  });

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: SeseAppBar(
        title: 'Help',
        automaticallyImplyLeading: false,
        leading: onBack != null
            ? IconButton(
                icon: const Icon(Icons.arrow_back),
                tooltip: 'Back to Home',
                onPressed: onBack,
              )
            : null,
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            child: ListTile(
              key: const Key('contact_driver_support_tile'),
              leading: const Icon(Icons.support_agent_rounded,
                  color: AppColors.seseGold),
              title: const Text('Contact Driver Support',
                  style: TextStyle(fontWeight: FontWeight.w600)),
              subtitle: Text(
                '24/7 live SeSe AI & human agent support for drivers',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              trailing: const Icon(Icons.chevron_right,
                  color: AppColors.seseGold),
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => SupportChatScreen(
                    user: user,
                    userRole: 'driver',
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
