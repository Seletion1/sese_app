import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:sese_core/sese_core.dart';
import '../services/driver_fleet_service.dart';
import '../../../widgets/map_provider.dart';
import 'widgets/vehicle_registration_form.dart';

class DriverFleetScreen extends StatefulWidget {
  final DriverFleetService fleetService;
  final String driverId;
  final RegionConfig? config;

  /// Test seams forwarded to the registration form.
  final Future<XFile?> Function({required ImageSource source})? pickImage;
  final Future<String> Function({
    required String docType,
    required String localPath,
  })? uploadDocument;
  final Future<DateTime?> Function(VehicleDocSlot slot)? pickExpiryDate;

  final bool isOnline;

  const DriverFleetScreen({
    super.key,
    required this.fleetService,
    this.driverId = 'current_driver',
    this.isOnline = false,
    this.config,
    this.pickImage,
    this.uploadDocument,
    this.pickExpiryDate,
  });

  @override
  State<DriverFleetScreen> createState() => _DriverFleetScreenState();
}

class _DriverFleetScreenState extends State<DriverFleetScreen> {
  List<VehicleModel> _vehicles = [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _loadFleetWithCache();
  }

  Future<void> _loadFleetWithCache() async {
    // 1. Instant local-first restore from LocalCacheService
    final cacheKey = 'driver_fleet_${widget.driverId}';
    final cachedData = LocalCacheService.instance.getJsonList(cacheKey);
    if (cachedData != null && cachedData.isNotEmpty) {
      try {
        final cachedVehicles = cachedData.map((json) => VehicleModel.fromMap(json)).toList();
        setState(() {
          _vehicles = cachedVehicles;
          _loading = false;
        });
      } catch (e) {
        debugPrint('DriverFleetScreen cache parse error: $e');
      }
    }

    // 2. Silent background sync
    final list = await widget.fleetService.getDriverFleet(widget.driverId);
    if (!mounted) return;
    setState(() {
      _vehicles = list;
      _loading = false;
    });

    // 3. Persist fresh data back to cache
    try {
      final jsonList = list.map((v) => v.toMap()).toList();
      await LocalCacheService.instance.setJsonList(cacheKey, jsonList);
    } catch (e) {
      debugPrint('DriverFleetScreen cache save error: $e');
    }
  }

  Future<void> _loadFleet() async {
    await _loadFleetWithCache();
  }

  Future<void> _onVehicleRegistered(VehicleModel newVeh) async {
    // Optimistically add the new vehicle to the in-memory list immediately so
    // the fleet list updates without waiting for a Firestore/cache round-trip.
    // The background fleet reload below reconciles any server-side differences.
    setState(() {
      _vehicles = [..._vehicles, newVeh];
      _loading = false;
    });
    if (!mounted) return;
    // Show the confirmation dialog immediately — before the background cache
    // refresh — so pumpAndSettle in widget tests can find the dialog without
    // waiting for SharedPreferences.getInstance() inside setJsonList().
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Row(
          children: [
            Icon(Icons.check_circle, color: Colors.orange),
            SizedBox(width: 8),
            Text('Vehicle Registered'),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Registered: ${newVeh.displayTitle}',
              style: const TextStyle(fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: Colors.orange.shade50,
                borderRadius: BorderRadius.circular(8),
              ),
              child: const Text(
                'Pending verification. Orders unavailable until approved.',
                style: TextStyle(fontSize: 12, color: Colors.brown),
              ),
            ),
          ],
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Understood'),
          ),
        ],
      ),
    );
    // Background fleet reconciliation: sync the in-memory optimistic update
    // with the Firestore/cache state. Fire-and-forget — the dialog is already
    // on screen so the user is not blocked while the cache writes.
    // ignore: discarded_futures
    _loadFleet();
  }

  /// Opens the registration form in a modal sheet.
  ///
  /// The form is deliberately not inline: it is a long, always-expanded
  /// document-upload form that pushed the actual fleet list below the fold.
  /// The sheet resolves to the registered vehicle, so the list refresh and the
  /// confirmation dialog only run after a real submission.
  Future<void> _openAddVehicleSheet() async {
    final registered = await showModalBottomSheet<VehicleModel>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      builder: (_) => _AddVehicleSheet(
        fleetService: widget.fleetService,
        driverId: widget.driverId,
        config: widget.config,
        pickImage: widget.pickImage,
        uploadDocument: widget.uploadDocument,
        pickExpiryDate: widget.pickExpiryDate,
      ),
    );
    if (registered == null || !mounted) return;
    await _onVehicleRegistered(registered);
  }

  /// Opens the registration form prefilled to edit and resubmit a rejected vehicle.
  Future<void> _openEditVehicleSheet(VehicleModel vehicle) async {
    final updated = await showModalBottomSheet<VehicleModel>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      builder: (_) => _AddVehicleSheet(
        fleetService: widget.fleetService,
        driverId: widget.driverId,
        config: widget.config,
        pickImage: widget.pickImage,
        uploadDocument: widget.uploadDocument,
        pickExpiryDate: widget.pickExpiryDate,
        vehicle: vehicle,
      ),
    );
    if (updated != null && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Vehicle updated and resubmitted for verification.'),
          backgroundColor: Colors.green,
        ),
      );
      _loadFleet();
    }
  }

  Future<void> _confirmRemoveVehicle(VehicleModel vehicle) async {
    if (widget.isOnline && vehicle.isActiveSelected) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Go offline before removing your active vehicle.'),
        ),
      );
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Remove Vehicle?'),
        content: Text(
          'Removing ${vehicle.displayTitle} (${vehicle.licensePlate}) will also release its plate number so it is no longer bound to this account.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      await widget.fleetService.releaseVehicle(
        driverId: widget.driverId,
        vehicleId: vehicle.id,
        isOnline: widget.isOnline,
      );
      if (!mounted) return;
      setState(() {
        _vehicles.removeWhere((v) => v.id == vehicle.id);
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Vehicle removed and plate number released.'),
          backgroundColor: Colors.green,
        ),
      );
      unawaited(_loadFleet());
    } on DriverFleetUploadException catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(e.userMessage)));
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not remove vehicle. Please try again.')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading && _vehicles.isEmpty) {
      // In widget tests the SeseShimmer's AnimationController.repeat() keeps
      // pumpAndSettle alive indefinitely. Use a non-animated placeholder so
      // tests can settle once loading completes.
      assert(!kReleaseMode || SeseUniversalMap.debugTileProviderOverride == null, 'FATAL: debugTileProviderOverride active in release build');
      final inTest = SeseUniversalMap.debugTileProviderOverride != null;
      return Scaffold(
        appBar: AppBar(title: const Text('My Vehicle Fleet')),
        body: inTest
            ? const SizedBox.shrink()
            : const Padding(
                padding: EdgeInsets.only(top: 16),
                child: SeseListSkeleton(itemCount: 4),
              ),
      );
    }

    return Scaffold(
      appBar: AppBar(
        title: const Text('My Vehicle Fleet'),
        actions: [
          IconButton(
            key: const Key('add_vehicle_app_bar_action'),
            tooltip: 'Add Vehicle',
            icon: const Icon(Icons.add),
            onPressed: _openAddVehicleSheet,
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        key: const Key('add_vehicle_fab'),
        onPressed: _openAddVehicleSheet,
        icon: const Icon(Icons.add),
        label: const Text('Add Vehicle'),
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (widget.isOnline) ...[
              Container(
                padding: const EdgeInsets.all(12),
                margin: const EdgeInsets.only(bottom: 12),
                decoration: BoxDecoration(
                  color: Colors.amber.shade100,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: Colors.amber.shade700, width: 1.5),
                ),
                child: Row(
                  children: [
                    Icon(Icons.warning_amber_rounded, color: Colors.amber.shade900, size: 24),
                    const SizedBox(width: 10),
                    const Expanded(
                      child: Text(
                        'Vehicle switching is disabled while ONLINE. You must toggle to OFFLINE state before changing your active shift vehicle.',
                        style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: Colors.black87),
                      ),
                    ),
                  ],
                ),
              ),
            ],
            _buildFleetSummaryCard(),
            const SizedBox(height: 16),
            Row(
              children: [
                const Expanded(
                  child: Text(
                    'Registered Fleet Vehicles',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                  ),
                ),
                TextButton.icon(
                  key: const Key('add_vehicle_header_button'),
                  onPressed: _openAddVehicleSheet,
                  icon: const Icon(Icons.add, size: 20),
                  label: const Text('Add Vehicle'),
                ),
              ],
            ),
            const SizedBox(height: 8),
            if (_vehicles.isEmpty)
              _buildEmptyState()
            else
              ..._vehicles.map((v) => _buildVehicleCard(v)),
            // Clearance for the extended FAB so the last card is never covered.
            const SizedBox(height: 72),
          ],
        ),
      ),
    );
  }

  Widget _buildEmptyState() {
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 32, horizontal: 16),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        children: [
          const Icon(Icons.directions_car_outlined, size: 40, color: Colors.grey),
          const SizedBox(height: 12),
          const Text(
            'No vehicles registered yet',
            style: TextStyle(fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 4),
          const Text(
            'Add your first vehicle to start receiving dispatch offers.',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12, color: Colors.grey),
          ),
        ],
      ),
    );
  }

  Widget _buildFleetSummaryCard() {
    final verifiedCount = _vehicles.where((v) => v.isApproved).length;
    final pendingCount = _vehicles.length - verifiedCount;

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.primaryContainer.withValues(alpha: 0.3),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          Expanded(child: _buildStatItem('Total Vehicles', '${_vehicles.length}')),
          Expanded(
            child: _buildStatItem(
              'Verified & Active',
              '$verifiedCount',
              color: Colors.green.shade800,
            ),
          ),
          Expanded(
            child: _buildStatItem(
              'Pending Review',
              '$pendingCount',
              color: Colors.orange.shade800,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildStatItem(String label, String value, {Color? color}) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          value,
          style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold, color: color),
        ),
        const SizedBox(height: 2),
        Text(
          label,
          textAlign: TextAlign.center,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 12, color: Colors.grey),
        ),
      ],
    );
  }

  Widget _buildVehicleCard(VehicleModel vehicle) {
    final isRejected = vehicle.isRejected;
    final isApproved = vehicle.isApproved;

    return Card(
      elevation: 2,
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                CircleAvatar(
                  backgroundColor: isApproved
                      ? Colors.green.shade100
                      : isRejected
                          ? Colors.red.shade100
                          : Colors.orange.shade100,
                  child: Icon(
                    vehicle.category == VehicleCategory.car
                        ? Icons.directions_car
                        : Icons.two_wheeler,
                    color: isApproved
                        ? Colors.green.shade800
                        : isRejected
                            ? Colors.red.shade800
                            : Colors.orange.shade800,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        vehicle.displayTitle,
                        style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
                      ),
                      Text(
                        'Category: ${vehicle.category.displayName} • Color: ${vehicle.color}',
                        style: const TextStyle(color: Colors.grey, fontSize: 12),
                      ),
                    ],
                  ),
                ),
                Chip(
                  label: Text(
                    vehicle.verificationStatus.displayName,
                    style: TextStyle(
                      color: isApproved
                          ? Colors.green.shade900
                          : isRejected
                              ? Colors.red.shade900
                              : Colors.orange.shade900,
                      fontWeight: FontWeight.bold,
                      fontSize: 11,
                    ),
                  ),
                  backgroundColor: isApproved
                      ? Colors.green.shade50
                      : isRejected
                          ? Colors.red.shade50
                          : Colors.orange.shade50,
                  side: BorderSide.none,
                ),
              ],
            ),
            if (isRejected && (vehicle.rejectionReason?.isNotEmpty == true)) ...[
              const SizedBox(height: 10),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Colors.red.shade50,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: Colors.red.shade200),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(Icons.error_outline,
                        size: 16, color: Colors.red.shade700),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        'Rejection reason: ${vehicle.rejectionReason}',
                        style: TextStyle(
                            fontSize: 12, color: Colors.red.shade900),
                      ),
                    ),
                  ],
                ),
              ),
            ],
            if (vehicle.category == VehicleCategory.car && vehicle.tier != null) ...[
              const SizedBox(height: 8),
              Row(
                children: [
                  const Text(
                    'Car Tier Class: ',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                  ),
                  Chip(
                    label: Text(
                      vehicle.tier!.defaultDisplayName,
                      style: const TextStyle(fontSize: 11, fontWeight: FontWeight.bold),
                    ),
                    backgroundColor: Colors.blue.shade50,
                    side: BorderSide.none,
                  ),
                ],
              ),
            ],
            const SizedBox(height: 16),
            Row(
              children: [
                Icon(
                  isApproved
                      ? Icons.check_circle
                      : isRejected
                          ? Icons.error_outline
                          : Icons.lock_clock,
                  size: 16,
                  color: isApproved
                      ? Colors.green
                      : isRejected
                          ? Colors.red
                          : Colors.orange,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    isApproved
                        ? 'Eligible for session dispatch.'
                        : isRejected
                            ? 'Vehicle rejected: orders unavailable'
                            : 'Pending verification: orders unavailable',
                    style: TextStyle(
                      fontSize: 12,
                      color: isApproved
                          ? Colors.green.shade800
                          : isRejected
                              ? Colors.red.shade800
                              : Colors.brown,
                      fontStyle: isApproved ? FontStyle.normal : FontStyle.italic,
                    ),
                  ),
                ),
                if (isRejected)
                  TextButton.icon(
                    key: Key('edit_vehicle_${vehicle.id}'),
                    icon: const Icon(Icons.edit, size: 14),
                    label: const Text('Edit & Resubmit'),
                    style: TextButton.styleFrom(
                      foregroundColor: AppColors.seseGold,
                      visualDensity: VisualDensity.compact,
                    ),
                    onPressed: () => _openEditVehicleSheet(vehicle),
                  ),
                if (!vehicle.isActiveSelected && (!isApproved || _vehicles.length > 1))
                  TextButton.icon(
                    key: Key('remove_vehicle_${vehicle.id}'),
                    icon: const Icon(Icons.delete_outline, size: 14),
                    label: const Text('Remove'),
                    style: TextButton.styleFrom(
                      foregroundColor: Colors.red.shade700,
                      visualDensity: VisualDensity.compact,
                    ),
                    onPressed: () => _confirmRemoveVehicle(vehicle),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Hosts [VehicleRegistrationForm] inside a draggable modal sheet.
///
/// The form is ~650 lines of inputs plus seven document-upload slots, so it
/// needs both its own scrolling and keyboard inset handling — hence
/// `DraggableScrollableSheet` (which supplies the scroll controller) rather
/// than a plain `SingleChildScrollView`.
class _AddVehicleSheet extends StatelessWidget {
  final DriverFleetService fleetService;
  final String driverId;
  final RegionConfig? config;
  final Future<XFile?> Function({required ImageSource source})? pickImage;
  final Future<String> Function({
    required String docType,
    required String localPath,
  })? uploadDocument;
  final Future<DateTime?> Function(VehicleDocSlot slot)? pickExpiryDate;
  final VehicleModel? vehicle;

  const _AddVehicleSheet({
    required this.fleetService,
    required this.driverId,
    this.config,
    this.pickImage,
    this.uploadDocument,
    this.pickExpiryDate,
    this.vehicle,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return ScaffoldMessenger(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: DraggableScrollableSheet(
          initialChildSize: 0.9,
          minChildSize: 0.5,
          maxChildSize: 0.95,
          expand: false,
          builder: (context, scrollController) {
            return Container(
              decoration: BoxDecoration(
                color: scheme.surface,
                borderRadius:
                    const BorderRadius.vertical(top: Radius.circular(20)),
              ),
              child: Column(
                children: [
                  // Drag handle; the sheet has no AppBar of its own so the form's
                  // own "Register New Vehicle to Fleet" heading serves as title.
                  Container(
                    margin: const EdgeInsets.only(top: 12, bottom: 4),
                    width: 40,
                    height: 4,
                    decoration: BoxDecoration(
                      color: scheme.outlineVariant,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                  Expanded(
                    child: SingleChildScrollView(
                      controller: scrollController,
                      padding: EdgeInsets.only(
                        // Lift the form above the soft keyboard.
                        bottom: MediaQuery.of(context).viewInsets.bottom + 24,
                      ),
                      child: VehicleRegistrationForm(
                        fleetService: fleetService,
                        driverId: driverId,
                        config: config,
                        pickImage: pickImage,
                        uploadDocument: uploadDocument,
                        pickExpiryDate: pickExpiryDate,
                        existingVehicle: vehicle,
                        // Pop with the vehicle so the caller refreshes the list
                        // only on a real submission, never on a dismissal.
                        onRegistered: (vehicle) =>
                            Navigator.of(context).pop(vehicle),
                      ),
                    ),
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
