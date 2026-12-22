import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:sese_core/sese_core.dart';

/// How a [PermissionItem] is requested and verified on the device.
enum PermissionKind {
  /// Standard OS runtime prompt (`permission_handler`), falling back to OS app
  /// settings when permanently denied.
  runtime,

  /// Background location upgrade (`Permission.locationAlways`), which requires
  /// foreground location first plus prominent disclosure before opening OS
  /// location settings ("Allow all the time").
  backgroundLocation,

  /// Special OS settings toggle that has no standard runtime prompt (e.g.
  /// Android Display Over Other Apps or Background Pop-ups / Full-Screen Intent).
  systemSettings,
}

/// Represents an individual permission requested during pre-flight onboarding
/// or from the unified "Permissions Required" board.
class PermissionItem {
  final String id;
  final String title;
  final String description;
  final String? limitedFeatureNote;
  final IconData icon;
  final Permission permission;
  final bool isMandatory;
  final PermissionKind kind;

  const PermissionItem({
    required this.id,
    required this.title,
    required this.description,
    this.limitedFeatureNote,
    required this.icon,
    required this.permission,
    this.isMandatory = true,
    this.kind = PermissionKind.runtime,
  });

  static bool get _isAndroidPlatform =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  /// Role-specific permission bundle for Customer / Rider & Courier Booking mode.
  static List<PermissionItem> bundleForCustomer() {
    return [
      const PermissionItem(
        id: 'location',
        title: 'Location Access',
        description:
            'Required to find nearby rides, pinpoint your pickup location, and track your trip or delivery in real time.',
        limitedFeatureNote:
            'Live map centering, pickup auto-detection, and route tracking.',
        icon: Icons.location_on_rounded,
        permission: Permission.locationWhenInUse,
        isMandatory: true,
      ),
      const PermissionItem(
        id: 'notifications',
        title: 'Notifications',
        description:
            'Required for instant ride updates, driver arrival alerts, chat messages, and secure delivery PINs.',
        limitedFeatureNote:
            'Instant ride updates, driver arrival alerts, and delivery PINs.',
        icon: Icons.notifications_active_rounded,
        permission: Permission.notification,
        isMandatory: true,
      ),
      const PermissionItem(
        id: 'photos_storage',
        title: 'Camera & Photos',
        description:
            'Used to capture verification selfies, upload ID documents, and share photos in trip or support chats.',
        limitedFeatureNote:
            'Identity verification photos and chat image attachments.',
        icon: Icons.camera_alt_rounded,
        permission: Permission.camera,
        isMandatory: false,
      ),
      const PermissionItem(
        id: 'microphone',
        title: 'Microphone (Calls & Voice)',
        description:
            'Used for secure in-app voice calls with your driver and sending voice notes in Support Chat.',
        limitedFeatureNote:
            'In-app voice calls with drivers and Support Chat voice notes.',
        icon: Icons.mic_rounded,
        permission: Permission.microphone,
        isMandatory: false,
      ),
      const PermissionItem(
        id: 'contacts',
        title: 'Contacts',
        description:
            'Optional: lets you pick a pickup or drop-off recipient name and phone number when booking deliveries or rides for someone else.',
        limitedFeatureNote:
            'Quickly autofilling pickup or drop-off recipient numbers from your address book.',
        icon: Icons.contacts_rounded,
        permission: Permission.contacts,
        isMandatory: false,
      ),
    ];
  }

  /// Role-specific permission bundle for Driver / Courier & Dispatch Partner mode.
  static List<PermissionItem> bundleForDriver() {
    return [
      const PermissionItem(
        id: 'precise_location',
        title: 'Precise Location',
        description:
            'Required to show your vehicle on the customer map, calculate exact route distances, and direct you to pickups and drop-offs.',
        limitedFeatureNote:
            'Going online, live map positioning, and turn-by-turn pickup routing.',
        icon: Icons.gps_fixed_rounded,
        permission: Permission.locationWhenInUse,
        isMandatory: true,
      ),
      const PermissionItem(
        id: 'background_location',
        title: 'Background Location',
        description:
            'Allows continuous live GPS tracking during active trips and deliveries while you switch to Google Maps, Waze, or lock your screen.',
        limitedFeatureNote:
            'Continuous live trip tracking when using external navigation apps or screen-off.',
        icon: Icons.my_location_rounded,
        permission: Permission.locationAlways,
        isMandatory: false,
        kind: PermissionKind.backgroundLocation,
      ),
      if (_isAndroidPlatform)
        const PermissionItem(
          id: 'foreground_location_service',
          title: 'Foreground Location Service',
          description:
              'Runs a visible "SeSe Driver Online / Active Trip" notification while you are online or on a trip so customers and dispatch receive live GPS updates even when using Google Maps or Waze.',
          limitedFeatureNote:
              'Persistent online tracking notification and uninterrupted live GPS updates during trips.',
          icon: Icons.navigation_rounded,
          permission: Permission.locationWhenInUse,
          isMandatory: true,
          kind: PermissionKind.runtime,
        ),
      const PermissionItem(
        id: 'notifications',
        title: 'Notifications',
        description:
            'Required to send instant ride and delivery offers, incoming call rings, earnings alerts, and critical system updates.',
        limitedFeatureNote:
            'Instant dispatch offers, incoming calls, and message alerts.',
        icon: Icons.notifications_active_rounded,
        permission: Permission.notification,
        isMandatory: true,
      ),
      const PermissionItem(
        id: 'photos_storage',
        title: 'Camera & Documents',
        description:
            'Used for capturing vehicle inspection photos, live plate verification, profile verification, and document uploads.',
        limitedFeatureNote:
            'Live plate verification, profile selfies, and vehicle document uploads.',
        icon: Icons.camera_alt_rounded,
        permission: Permission.camera,
        isMandatory: false,
      ),
      const PermissionItem(
        id: 'microphone',
        title: 'Microphone (Calls & Voice)',
        description:
            'Used for secure in-app voice calls with riders or recipients and sending voice notes in Support Chat.',
        limitedFeatureNote:
            'In-app voice calls with riders/recipients and Support Chat voice notes.',
        icon: Icons.mic_rounded,
        permission: Permission.microphone,
        isMandatory: false,
      ),
      if (_isAndroidPlatform) ...const [
        PermissionItem(
          id: 'overlay_bubble',
          title: 'Display Over Other Apps',
          description:
              'Required to show your online SeSe quick-return bubble and surface incoming order requests immediately while using other apps.',
          limitedFeatureNote:
              'Floating quick-return bubble and instant offer pop-ups while outside the app.',
          icon: Icons.layers_rounded,
          permission: Permission.systemAlertWindow,
          isMandatory: true,
          kind: PermissionKind.systemSettings,
        ),
        PermissionItem(
          id: 'background_popups',
          title: 'Background Pop-ups & Full-Screen Alerts',
          description:
              'Allows incoming in-app voice calls and urgent ride or delivery alerts to pop up from the background or wake the lock screen.',
          limitedFeatureNote:
              'Waking the screen for incoming voice calls and urgent ride or delivery cards.',
          icon: Icons.open_in_new_rounded,
          permission: Permission.systemAlertWindow,
          isMandatory: false,
          kind: PermissionKind.systemSettings,
        ),
      ],
    ];
  }

  /// Resolves the permission bundle appropriate for [role].
  static List<PermissionItem> bundleForRole(UserRole role) {
    switch (role) {
      case UserRole.driver:
        return bundleForDriver();
      case UserRole.customer:
      case UserRole.admin:
      case UserRole.superRole:
      case UserRole.agent:
        return bundleForCustomer();
    }
  }
}
