import 'package:flutter/foundation.dart';

import '../../staff/services/hub_access_service.dart';

/// Routes push notification taps in SeseHub directly to the matching module tab.
class HubPushRouter {
  HubPushRouter._();

  static const String topicSupportAlerts = 'admin_support_alerts';
  static const String topicReviewAlerts = 'hub_review_alerts';

  static const String prefSupportAlerts = 'hub_setting_support_alerts_enabled';
  static const String prefReviewAlerts = 'hub_setting_review_alerts_enabled';

  /// Latest tab requested by tapping a Hub push notification.
  static final ValueNotifier<HubTab?> pendingTab = ValueNotifier<HubTab?>(null);

  static HubTab? tabForPayload(Map<String, String> data) {
    final targetTab = (data['targetTab'] ?? '').trim().toLowerCase();
    switch (targetTab) {
      case 'trips':
      case 'rides':
      case 'active_rides':
        return HubTab.activeRides;
      case 'support':
        return HubTab.support;
      case 'fleet':
      case 'approvals':
        return HubTab.fleet;
      case 'onboarding':
        return HubTab.onboarding;
      case 'ratings':
      case 'low_ratings':
        return HubTab.ratings;
      case 'config':
      case 'withdrawals':
        return HubTab.config;
    }

    final type = (data['type'] ?? '').trim().toLowerCase();
    if (type == 'sos_alert') {
      return HubTab.activeRides;
    }
    if (type.startsWith('support_') || type.startsWith('chat_')) {
      return HubTab.support;
    }
    if (type.contains('kyc') ||
        type.contains('photo') ||
        type.contains('vehicle') ||
        type.contains('renewal')) {
      return HubTab.fleet;
    }
    if (type == 'agent_application') {
      return HubTab.onboarding;
    }
    if (type == 'low_rating_review') {
      return HubTab.ratings;
    }
    if (type == 'withdrawal_request') {
      return HubTab.config;
    }
    if ((data['chatId'] ?? data['sessionId'] ?? '').trim().isNotEmpty) {
      return HubTab.support;
    }
    return null;
  }

  static void handleTap(Map<String, String> data) {
    final tab = tabForPayload(data);
    if (tab != null) {
      pendingTab.value = tab;
    }
  }
}
