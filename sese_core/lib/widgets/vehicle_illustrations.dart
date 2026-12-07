import 'package:flutter/material.dart';

import '../models/vehicle_category.dart';
import '../services/icon_cache_service.dart';
import '../theme/app_theme.dart';

/// Illustration key for SeSe's service cards and vehicle categories.
///
/// Delivery categories map 1:1 except [VehicleCategory.car], which renders
/// as [sedan]. Passenger tiers ([RideTier]) step up the sedan ladder:
/// comfort → [comfort], premium → [premium], luxe → [luxe].
enum VehicleArt {
  bicycle,
  motorcycle,
  keke,
  sedan,
  comfort,
  premium,
  luxe,
  van,
  truck,
  bookRide,
  packageSend,
  packageReceive;

  /// Delivery-category mapping (`car` renders as the standard sedan).
  static VehicleArt fromCategory(VehicleCategory category) {
    switch (category) {
      case VehicleCategory.bicycle:
        return VehicleArt.bicycle;
      case VehicleCategory.motorcycle:
        return VehicleArt.motorcycle;
      case VehicleCategory.tricycle:
        return VehicleArt.keke;
      case VehicleCategory.car:
        return VehicleArt.sedan;
      case VehicleCategory.van:
        return VehicleArt.van;
      case VehicleCategory.truck:
        return VehicleArt.truck;
    }
  }

  /// Server ride-tier-id mapping (`comfort`/`premium`/`luxe`/`tricycle`).
  /// Unknown ids fall back to the standard comfort sedan — never blank.
  static VehicleArt fromTierId(String tierId) {
    switch (tierId.toLowerCase()) {
      case 'premium':
        return VehicleArt.premium;
      case 'luxe':
      case 'super':
        return VehicleArt.luxe;
      case 'tricycle':
      case 'keke':
        return VehicleArt.keke;
      case 'comfort':
        return VehicleArt.comfort;
      default:
        return VehicleArt.sedan;
    }
  }
}

/// Renders SeSe service and vehicle icons from the persistent local disk cache
/// (synced live from Firestore `system_configs/ui_icons` + Firebase Storage),
/// falling back seamlessly to high-resolution bundled PNG assets
/// (`assets/icons/services/` and `assets/icons/vehicles/`) while downloading on
/// first launch or when offline.
class VehicleIllustration extends StatelessWidget {
  /// Which illustration to render.
  final VehicleArt art;

  /// Render height in logical pixels; width follows the 5:3 canvas ratio.
  final double height;

  /// When true, a soft gold under-glow is painted beneath the icon.
  final bool selected;

  /// Optional accent override. Defaults to [AppColors.seseGold].
  final Color? accentColor;

  const VehicleIllustration({
    super.key,
    required this.art,
    this.height = 40,
    this.selected = false,
    this.accentColor,
  });

  /// Fixed canvas ratio (5:3) for consistent alignment across cards and rows.
  static const double aspectRatio = 5 / 3;

  /// Returns the corresponding [IconCacheService] manifest key for [art].
  static String iconKeyFor(VehicleArt art) {
    switch (art) {
      case VehicleArt.bicycle:
        return 'vehicle_bicycle';
      case VehicleArt.motorcycle:
        return 'vehicle_motorcycle';
      case VehicleArt.keke:
        return 'vehicle_keke';
      case VehicleArt.sedan:
        return 'vehicle_sedan';
      case VehicleArt.comfort:
        return 'vehicle_comfort';
      case VehicleArt.premium:
        return 'vehicle_premium';
      case VehicleArt.luxe:
        return 'vehicle_luxe';
      case VehicleArt.van:
        return 'vehicle_van';
      case VehicleArt.truck:
        return 'vehicle_truck';
      case VehicleArt.bookRide:
        return 'service_book_ride';
      case VehicleArt.packageSend:
        return 'sender_box';
      case VehicleArt.packageReceive:
        return 'receiver_box';
    }
  }

  /// Last-resort Material icon used only if both disk cache and bundled PNG
  /// assets are unavailable (e.g. stripped test environments).
  static IconData _fallbackIconData(VehicleArt art) {
    switch (art) {
      case VehicleArt.bicycle:
        return Icons.pedal_bike_rounded;
      case VehicleArt.motorcycle:
        return Icons.two_wheeler_rounded;
      case VehicleArt.keke:
        return Icons.electric_rickshaw_rounded;
      case VehicleArt.sedan:
      case VehicleArt.comfort:
      case VehicleArt.premium:
      case VehicleArt.luxe:
      case VehicleArt.bookRide:
        return Icons.directions_car_filled_rounded;
      case VehicleArt.van:
        return Icons.airport_shuttle_rounded;
      case VehicleArt.truck:
        return Icons.local_shipping_rounded;
      case VehicleArt.packageSend:
        return Icons.outbox_rounded;
      case VehicleArt.packageReceive:
        return Icons.move_to_inbox_rounded;
    }
  }

  @override
  Widget build(BuildContext context) {
    final accent = accentColor ?? AppColors.seseGold;
    final w = height * aspectRatio;
    final key = iconKeyFor(art);

    final lastResortFallback = Center(
      child: Icon(
        _fallbackIconData(art),
        size: height * 0.72,
        color: accent,
      ),
    );

    return SizedBox(
      width: w,
      height: height,
      child: Stack(
        alignment: Alignment.center,
        children: [
          if (selected)
            Positioned(
              bottom: 0,
              child: Container(
                width: w * 0.75,
                height: 4,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(2),
                  boxShadow: [
                    BoxShadow(
                      color: accent.withValues(alpha: 0.45),
                      blurRadius: 6,
                      spreadRadius: 2,
                    ),
                  ],
                ),
              ),
            ),
          IconCacheService.instance.buildIcon(
            key,
            width: w,
            height: height,
            fit: BoxFit.contain,
            fallback: lastResortFallback,
          ),
        ],
      ),
    );
  }
}
