import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:sese_core/sese_core.dart';

import '../../services/driver_fleet_service.dart';
import 'guided_photo_sample_illustration.dart';

sealed class _FleetWizardStep {
  const _FleetWizardStep();
}

class _StepVehicleType extends _FleetWizardStep {
  const _StepVehicleType();
}

class _StepVehicleDetails extends _FleetWizardStep {
  const _StepVehicleDetails();
}

class _StepPlateNumber extends _FleetWizardStep {
  const _StepPlateNumber();
}

class _StepGuidedSlot extends _FleetWizardStep {
  final VehicleDocSlot slot;
  const _StepGuidedSlot(this.slot);
}

class _StepReviewSubmit extends _FleetWizardStep {
  const _StepReviewSubmit();
}

/// Full-screen, step-by-step **Manage Fleet / Register New Vehicle Wizard**
/// (one requirement per screen) with bold native vector photo guides before
/// camera capture.
///
/// Respects live switches from `platformConfig/driverOnboardingConfig`
/// (`requireFullInspectionPhotos`, `requireVehicleLicense`,
/// `requireVehicleInsurance`, `requireRoadworthiness`) and skips any step
/// whose switch is `false`.
class VehicleRegistrationWizardScreen extends StatefulWidget {
  final DriverFleetService fleetService;
  final String driverId;
  final RegionConfig? config;
  final VehicleModel? existingVehicle;
  final DriverOnboardingConfig? onboardingConfig;
  final void Function(VehicleModel vehicle)? onRegistered;

  /// Optional test seams.
  final Future<XFile?> Function({required ImageSource source})? pickImage;
  final Future<String> Function({
    required String docType,
    required String localPath,
  })? uploadDocument;

  const VehicleRegistrationWizardScreen({
    super.key,
    required this.fleetService,
    required this.driverId,
    this.config,
    this.existingVehicle,
    this.onboardingConfig,
    this.onRegistered,
    this.pickImage,
    this.uploadDocument,
  });

  @override
  State<VehicleRegistrationWizardScreen> createState() =>
      _VehicleRegistrationWizardScreenState();
}

class _VehicleRegistrationWizardScreenState
    extends State<VehicleRegistrationWizardScreen> {
  VehicleCategory _category = VehicleCategory.motorcycle;
  String? _make;
  final _makeCustomCtrl = TextEditingController();
  String? _model;
  final _modelCustomCtrl = TextEditingController();
  int? _year;
  final _yearCustomCtrl = TextEditingController();
  bool _yearOther = false;
  String? _color;
  final _colorCustomCtrl = TextEditingController();
  final _plateCtrl = TextEditingController();

  final Map<String, String> _uploadedUrls = {};
  final Map<String, String> _localPaths = {};
  final Map<String, DateTime> _documentExpiries = {};

  int _stepIndex = 0;
  bool _uploading = false;
  bool _submitting = false;
  String? _error;

  DriverOnboardingConfig _liveConfig =
      DriverOnboardingConfigService.instance.currentConfig;
  StreamSubscription<DriverOnboardingConfig>? _cfgSub;

  DriverOnboardingConfig get _activeConfig =>
      widget.onboardingConfig ?? _liveConfig;

  VehicleDocumentRequirements get _req =>
      VehicleDocumentRequirements.forCategory(
        _category,
        onboardingConfig: _activeConfig,
      );

  List<String> get _makes => catalogMakes[catalogGroupFor(_category)] ?? [];
  List<String>? get _models => catalogModelsFor(_category, _make);

  String get _effectiveMake =>
      _make == otherOption ? _makeCustomCtrl.text.trim() : (_make ?? '');
  String get _effectiveModel {
    if (_models == null) return _modelCustomCtrl.text.trim();
    return _model == otherOption
        ? _modelCustomCtrl.text.trim()
        : (_model ?? '');
  }

  String get _effectiveColor =>
      _color == otherOption ? _colorCustomCtrl.text.trim() : (_color ?? '');
  int? get _effectiveYear {
    if (_year != null) return _year;
    if (!_yearOther) return null;
    final y = int.tryParse(_yearCustomCtrl.text.trim());
    if (y == null || y < 1995 || y > DateTime.now().year + 1) return null;
    return y;
  }

  @override
  void initState() {
    super.initState();
    if (widget.onboardingConfig == null) {
      _cfgSub =
          DriverOnboardingConfigService.instance.streamConfig().listen((c) {
        if (mounted && c != _liveConfig) {
          setState(() => _liveConfig = c);
        }
      });
    }
    final ev = widget.existingVehicle;
    if (ev != null) {
      _category = ev.category;
      final groupMakes = catalogMakes[catalogGroupFor(ev.category)] ?? [];
      if (groupMakes.contains(ev.make)) {
        _make = ev.make;
      } else {
        _make = otherOption;
        _makeCustomCtrl.text = ev.make;
      }
      final models = catalogModelsFor(ev.category, ev.make) ?? [];
      if (models.contains(ev.model)) {
        _model = ev.model;
      } else {
        _model = otherOption;
        _modelCustomCtrl.text = ev.model;
      }
      if (catalogColors.contains(ev.color)) {
        _color = ev.color;
      } else {
        _color = otherOption;
        _colorCustomCtrl.text = ev.color;
      }
      if (catalogYears().contains(ev.year)) {
        _year = ev.year;
      } else {
        _yearOther = true;
        _yearCustomCtrl.text = ev.year.toString();
      }
      _plateCtrl.text = ev.licensePlate;
      for (final slot in _req.slots) {
        final url = ev.documents[slot.label] ?? ev.documents[slot.key];
        if (url != null && url.isNotEmpty) _uploadedUrls[slot.key] = url;
        final exp = ev.documentExpiries[slot.key];
        if (exp != null) _documentExpiries[slot.key] = exp;
      }
    }
  }

  @override
  void dispose() {
    _cfgSub?.cancel();
    _makeCustomCtrl.dispose();
    _modelCustomCtrl.dispose();
    _yearCustomCtrl.dispose();
    _colorCustomCtrl.dispose();
    _plateCtrl.dispose();
    super.dispose();
  }

  List<_FleetWizardStep> _buildSteps() {
    final req = _req;
    return [
      const _StepVehicleType(),
      const _StepVehicleDetails(),
      if (req.requiresLicensePlate) const _StepPlateNumber(),
      for (final slot in req.inspections) _StepGuidedSlot(slot),
      for (final slot in req.documents) _StepGuidedSlot(slot),
      const _StepReviewSubmit(),
    ];
  }

  GuidedSampleKind _sampleKindFor(VehicleDocSlot slot) {
    if (slot.kind == VehicleDocKind.document) {
      return GuidedSampleKind.vehicleDocument;
    }
    switch (slot.key) {
      case 'inspection_side_view':
        return GuidedSampleKind.motorcycleSide;
      case 'inspection_rear_plate':
        return _category == VehicleCategory.tricycle
            ? GuidedSampleKind.tricycleRear
            : GuidedSampleKind.motorcycleRear;
      case 'inspection_front_plate':
        return _category == VehicleCategory.tricycle
            ? GuidedSampleKind.tricycleFront
            : GuidedSampleKind.motorcycleFront;
      case 'inspection_front':
        if (_category == VehicleCategory.van) return GuidedSampleKind.vanFront;
        if (_category == VehicleCategory.truck) {
          return GuidedSampleKind.truckFront;
        }
        return GuidedSampleKind.carFront;
      case 'inspection_rear':
        if (_category == VehicleCategory.van) return GuidedSampleKind.vanRear;
        if (_category == VehicleCategory.truck) {
          return GuidedSampleKind.truckRear;
        }
        return GuidedSampleKind.carRear;
      case 'inspection_driver_side':
      case 'inspection_passenger_side':
        return GuidedSampleKind.carSide;
      case 'inspection_interior':
        return GuidedSampleKind.carInterior;
      case 'inspection_side_profile':
        return GuidedSampleKind.bicycleSide;
      default:
        return _category == VehicleCategory.motorcycle ||
                _category == VehicleCategory.tricycle
            ? GuidedSampleKind.motorcycleRear
            : GuidedSampleKind.carFront;
    }
  }

  String _stepTitleFor(VehicleDocSlot slot) {
    switch (slot.key) {
      case 'inspection_side_view':
        return 'Side View Photo';
      case 'inspection_rear_plate':
      case 'inspection_rear':
        return 'Rear Plate Photo';
      case 'inspection_front_plate':
      case 'inspection_front':
        return 'Front Plate Photo';
      default:
        return slot.label;
    }
  }

  String _shortCaptionFor(VehicleDocSlot slot) {
    switch (slot.key) {
      case 'inspection_side_view':
        return 'Side Photo';
      case 'inspection_rear_plate':
      case 'inspection_rear':
        return 'Rear Photo';
      case 'inspection_front_plate':
      case 'inspection_front':
        return 'Front Photo';
      case 'inspection_driver_side':
        return 'Left Side';
      case 'inspection_passenger_side':
        return 'Right Side';
      case 'inspection_interior':
        return 'Interior';
      case 'inspection_side_profile':
        return 'Side Profile';
      default:
        return slot.label;
    }
  }

  String _tipFor(VehicleDocSlot slot) {
    if (slot.key == 'inspection_side_view') {
      return 'Take a clear photo of the full side of your motorcycle.';
    }
    if (slot.key == 'inspection_rear_plate') {
      return 'Take a clear photo of the back of your ${_category.displayName.toLowerCase()}. Make sure the plate number is clearly visible.';
    }
    if (slot.guide.isNotEmpty) return slot.guide;
    return 'Place your ${slot.label} flat in good light so every detail is clearly readable.';
  }

  Future<void> _captureSlot(
    VehicleDocSlot slot, {
    ImageSource source = ImageSource.camera,
  }) async {
    if (_uploading || _submitting) return;
    if (widget.pickImage == null) {
      final perm = await MediaPermissionService.ensureFor(source);
      if (!mounted) return;
      if (perm != MediaPermissionOutcome.granted) {
        await MediaPermissionService.promptIfPermanentlyDenied(context);
        return;
      }
    }
    try {
      final file = widget.pickImage != null
          ? await widget.pickImage!(source: source)
          : await ImageCompressionService.pickAndCompressImage(
              source: source,
              maxDimension: 1600,
              quality: 85,
              targetScreen: 'driver_fleet_wizard',
              targetField: slot.key,
              userId: widget.driverId,
            );
      if (file == null || !mounted) return;
      setState(() {
        _uploading = true;
        _error = null;
      });
      final url = widget.uploadDocument != null
          ? await widget.uploadDocument!(
              docType: slot.label,
              localPath: file.path,
            )
          : await widget.fleetService.uploadVehicleDocument(
              driverId: widget.driverId,
              docType: slot.label,
              localPath: file.path,
            );
      if (!mounted) return;
      setState(() {
        _uploadedUrls[slot.key] = url;
        _localPaths[slot.key] = file.path;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = sanitizedVehicleUploadMessage(e, slot.label));
    } finally {
      if (mounted) setState(() => _uploading = false);
    }
  }

  Future<void> _pickExpiry(VehicleDocSlot slot) async {
    final now = DateTime.now();
    final cur = _documentExpiries[slot.key];
    final picked = await showDatePicker(
      context: context,
      initialDate: cur != null && cur.isAfter(now)
          ? cur
          : now.add(const Duration(days: 365)),
      firstDate: now,
      lastDate: now.add(const Duration(days: 365 * 10)),
      helpText: '${slot.label} Expiry Date',
    );
    if (picked != null && mounted) {
      setState(() {
        _documentExpiries[slot.key] = picked;
        _error = null;
      });
    }
  }

  Future<void> _submit() async {
    if (_submitting || _uploading) return;
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      final docs = {
        for (final slot in _req.slots)
          if (_uploadedUrls[slot.key] != null)
            slot.label: _uploadedUrls[slot.key]!,
      };
      final thresholds =
          widget.config?.carTierThresholds ?? const CarTierThresholds();
      final VehicleModel vehicle;
      if (widget.existingVehicle != null) {
        vehicle = await widget.fleetService.resubmitVehicle(
          driverId: widget.driverId,
          vehicleId: widget.existingVehicle!.id,
          category: _category,
          make: _effectiveMake,
          model: _effectiveModel,
          year: _effectiveYear!,
          licensePlate: _plateCtrl.text.trim().toUpperCase(),
          color: _effectiveColor,
          documents: docs,
          documentExpiries: Map<String, DateTime>.from(_documentExpiries),
          thresholds: thresholds,
        );
      } else {
        vehicle = await widget.fleetService.registerVehicle(
          driverId: widget.driverId,
          category: _category,
          make: _effectiveMake,
          model: _effectiveModel,
          year: _effectiveYear!,
          licensePlate: _plateCtrl.text.trim().toUpperCase(),
          color: _effectiveColor,
          documents: docs,
          documentExpiries: Map<String, DateTime>.from(_documentExpiries),
          thresholds: thresholds,
        );
      }
      if (!mounted) return;
      widget.onRegistered?.call(vehicle);
      Navigator.of(context).pop(vehicle);
    } on DriverFleetUploadException catch (e) {
      if (!mounted) return;
      setState(() => _error = e.userMessage);
    } catch (_) {
      if (!mounted) return;
      setState(() => _error = 'Could not register vehicle. Please try again.');
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final steps = _buildSteps();
    final idx = _stepIndex.clamp(0, steps.length - 1);
    final step = steps[idx];
    final progress = (idx + 1) / steps.length;

    void goBack() {
      setState(() => _error = null);
      if (idx > 0) {
        setState(() => _stepIndex = idx - 1);
      } else {
        Navigator.of(context).pop();
      }
    }

    Future<void> onPrimary() async {
      switch (step) {
        case _StepVehicleType():
          setState(() {
            _error = null;
            _stepIndex = idx + 1;
          });
        case _StepVehicleDetails():
          if (_effectiveMake.isEmpty ||
              _effectiveModel.isEmpty ||
              _effectiveYear == null ||
              _effectiveColor.isEmpty) {
            setState(
              () => _error = 'Please complete Make, Model, Year, and Color.',
            );
            return;
          }
          setState(() {
            _error = null;
            _stepIndex = idx + 1;
          });
        case _StepPlateNumber():
          if (_plateCtrl.text.trim().length < 5) {
            setState(
              () => _error = 'Please enter a valid License Plate Number.',
            );
            return;
          }
          setState(() {
            _error = null;
            _stepIndex = idx + 1;
          });
        case _StepGuidedSlot(:final slot):
          final hasFile = (_uploadedUrls[slot.key] ?? '').isNotEmpty;
          if (!hasFile) {
            await _captureSlot(slot, source: ImageSource.camera);
            return;
          }
          if (slot.requiresExpiry && _documentExpiries[slot.key] == null) {
            setState(
              () => _error = 'Please select the expiry date for ${slot.label}.',
            );
            return;
          }
          setState(() {
            _error = null;
            _stepIndex = idx + 1;
          });
        case _StepReviewSubmit():
          await _submit();
      }
    }

    final String primaryLabel;
    if (step is _StepReviewSubmit) {
      primaryLabel = _submitting
          ? 'Submitting…'
          : (widget.existingVehicle != null
              ? 'Resubmit Vehicle'
              : 'Submit Vehicle');
    } else if (step is _StepGuidedSlot &&
        (_uploadedUrls[step.slot.key] ?? '').isNotEmpty) {
      primaryLabel = 'Next';
    } else {
      primaryLabel = _uploading ? 'Uploading…' : 'Continue';
    }

    return Scaffold(
      backgroundColor: cs.surface,
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(8, 8, 12, 4),
                  child: Row(
                    children: [
                      IconButton(
                        key: const Key('fleet_wizard_back_btn'),
                        onPressed: _submitting ? null : goBack,
                        icon: const Icon(Icons.arrow_back),
                      ),
                      Expanded(
                        child: Text(
                          'Step ${idx + 1} of ${steps.length}',
                          textAlign: TextAlign.center,
                          style: tt.labelLarge?.copyWith(
                            color: cs.onSurfaceVariant,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      TextButton(
                        key: const Key('fleet_wizard_close_btn'),
                        onPressed: _submitting
                            ? null
                            : () => Navigator.of(context).pop(),
                        child: const Text('Close'),
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: LinearProgressIndicator(
                      value: progress,
                      minHeight: 4,
                      backgroundColor: cs.surfaceContainerHighest,
                      valueColor: AlwaysStoppedAnimation<Color>(cs.primary),
                    ),
                  ),
                ),
                Expanded(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(20, 20, 20, 24),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (_error != null) ...[
                          Container(
                            margin: const EdgeInsets.only(bottom: 14),
                            padding: const EdgeInsets.all(12),
                            decoration: BoxDecoration(
                              color: cs.errorContainer,
                              borderRadius: BorderRadius.circular(14),
                            ),
                            child: Text(
                              _error!,
                              style: tt.bodySmall?.copyWith(
                                color: cs.onErrorContainer,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                        _buildStepBody(context, step),
                      ],
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
                  child: FilledButton(
                    key: const Key('fleet_wizard_primary_btn'),
                    onPressed: (_uploading || _submitting) ? null : onPrimary,
                    child: (_uploading || _submitting)
                        ? SizedBox(
                            height: 20,
                            width: 20,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: cs.onPrimary,
                            ),
                          )
                        : Text(primaryLabel),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildStepBody(BuildContext context, _FleetWizardStep step) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;

    switch (step) {
      case _StepVehicleType():
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'Select vehicle type',
              style: tt.headlineSmall?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 6),
            Text(
              'Choose the category of the vehicle you want to add to your fleet.',
              style: tt.bodyMedium?.copyWith(color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 20),
            for (final cat in VehicleCategory.values) ...[
              _CategoryOptionTile(
                category: cat,
                selected: _category == cat,
                onTap: () {
                  if (_category == cat) return;
                  setState(() {
                    _category = cat;
                    _make = null;
                    _model = null;
                    _makeCustomCtrl.clear();
                    _modelCustomCtrl.clear();
                    _uploadedUrls.clear();
                    _localPaths.clear();
                    _documentExpiries.clear();
                  });
                },
              ),
              const SizedBox(height: 10),
            ],
          ],
        );

      case _StepVehicleDetails():
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'Vehicle details',
              style: tt.headlineSmall?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 6),
            Text(
              'Enter the Make, Model, Year, and Color of your ${_category.displayName}.',
              style: tt.bodyMedium?.copyWith(color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 20),
            DropdownButtonFormField<String>(
              initialValue: _make,
              isExpanded: true,
              decoration: const InputDecoration(
                labelText: 'Vehicle Make',
                hintText: 'Select make',
              ),
              items: [
                for (final m in _makes)
                  DropdownMenuItem(
                    value: m,
                    child: Text(m, overflow: TextOverflow.ellipsis),
                  ),
                const DropdownMenuItem(
                  value: otherOption,
                  child: Text(otherOption),
                ),
              ],
              onChanged: (v) => setState(() {
                _make = v;
                _model = null;
                _modelCustomCtrl.clear();
              }),
            ),
            if (_make == otherOption) ...[
              const SizedBox(height: 12),
              TextFormField(
                controller: _makeCustomCtrl,
                decoration: const InputDecoration(
                  labelText: 'Custom Make',
                  hintText: 'e.g. Innoson',
                ),
              ),
            ],
            const SizedBox(height: 14),
            if (_models == null)
              TextFormField(
                controller: _modelCustomCtrl,
                enabled: _make != null,
                decoration: InputDecoration(
                  labelText: 'Vehicle Model',
                  hintText: _make == null ? 'Select make first' : 'e.g. Fox RS',
                ),
              )
            else
              DropdownButtonFormField<String>(
                initialValue: _model,
                isExpanded: true,
                decoration: const InputDecoration(
                  labelText: 'Vehicle Model',
                  hintText: 'Select model',
                ),
                items: [
                  for (final m in _models!)
                    DropdownMenuItem(
                      value: m,
                      child: Text(m, overflow: TextOverflow.ellipsis),
                    ),
                  const DropdownMenuItem(
                    value: otherOption,
                    child: Text(otherOption),
                  ),
                ],
                onChanged: (v) => setState(() {
                  _model = v;
                  _modelCustomCtrl.clear();
                }),
              ),
            if (_model == otherOption) ...[
              const SizedBox(height: 12),
              TextFormField(
                controller: _modelCustomCtrl,
                decoration: const InputDecoration(
                  labelText: 'Custom Model',
                ),
              ),
            ],
            const SizedBox(height: 14),
            Row(
              children: [
                Expanded(
                  child: DropdownButtonFormField<String>(
                    initialValue: _yearOther ? otherOption : _year?.toString(),
                    isExpanded: true,
                    decoration: const InputDecoration(labelText: 'Year'),
                    items: [
                      for (final y in catalogYears())
                        DropdownMenuItem(value: '$y', child: Text('$y')),
                      const DropdownMenuItem(
                        value: otherOption,
                        child: Text(otherOption),
                      ),
                    ],
                    onChanged: (v) => setState(() {
                      if (v == otherOption) {
                        _year = null;
                        _yearOther = true;
                      } else {
                        _year = int.tryParse(v ?? '');
                        _yearOther = false;
                        _yearCustomCtrl.clear();
                      }
                    }),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: DropdownButtonFormField<String>(
                    initialValue: _color,
                    isExpanded: true,
                    decoration: const InputDecoration(
                      labelText: 'Color',
                      hintText: 'Select color',
                    ),
                    items: [
                      for (final c in catalogColors)
                        DropdownMenuItem(value: c, child: Text(c)),
                      const DropdownMenuItem(
                        value: otherOption,
                        child: Text(otherOption),
                      ),
                    ],
                    onChanged: (v) => setState(() {
                      _color = v;
                      _colorCustomCtrl.clear();
                    }),
                  ),
                ),
              ],
            ),
            if (_yearOther) ...[
              const SizedBox(height: 12),
              TextFormField(
                controller: _yearCustomCtrl,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(
                  labelText: 'Custom Year',
                  hintText: 'e.g. 1994',
                ),
              ),
            ],
            if (_color == otherOption) ...[
              const SizedBox(height: 12),
              TextFormField(
                controller: _colorCustomCtrl,
                decoration: const InputDecoration(
                  labelText: 'Custom Color',
                ),
              ),
            ],
          ],
        );

      case _StepPlateNumber():
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'License plate number',
              style: tt.headlineSmall?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 6),
            Text(
              'Enter the registration plate number exactly as shown on your vehicle.',
              style: tt.bodyMedium?.copyWith(color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 22),
            TextFormField(
              key: const Key('fleet_wizard_plate_field'),
              controller: _plateCtrl,
              textCapitalization: TextCapitalization.characters,
              decoration: const InputDecoration(
                labelText: 'License Plate Number',
                hintText: 'e.g. LAG-123-XY',
              ),
            ),
          ],
        );

      case _StepGuidedSlot(:final slot):
        final hasFile = (_uploadedUrls[slot.key] ?? '').isNotEmpty;
        final localPath = _localPaths[slot.key];
        final exp = _documentExpiries[slot.key];
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              _stepTitleFor(slot),
              style: tt.headlineSmall?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 10),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.check, size: 18, color: cs.onSurface),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _tipFor(slot),
                    style: tt.bodyMedium?.copyWith(
                      color: cs.onSurfaceVariant,
                      height: 1.35,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 24),
            if (hasFile) ...[
              ClipRRect(
                borderRadius: BorderRadius.circular(18),
                child: localPath != null && File(localPath).existsSync()
                    ? Image.file(
                        File(localPath),
                        height: 240,
                        width: double.infinity,
                        fit: BoxFit.cover,
                      )
                    : Container(
                        height: 200,
                        color: cs.surfaceContainerHighest,
                        child: Center(
                          child: Icon(
                            Icons.check_circle_rounded,
                            size: 56,
                            color: cs.primary,
                          ),
                        ),
                      ),
              ),
              const SizedBox(height: 12),
              Center(
                child: TextButton.icon(
                  onPressed: _uploading
                      ? null
                      : () => _captureSlot(slot, source: ImageSource.camera),
                  icon: const Icon(Icons.refresh),
                  label: const Text('Retake Photo'),
                ),
              ),
              if (slot.requiresExpiry) ...[
                const SizedBox(height: 12),
                Material(
                  color: cs.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(14),
                  clipBehavior: Clip.antiAlias,
                  child: ListTile(
                    leading: Icon(
                      Icons.calendar_today_outlined,
                      color: cs.primary,
                    ),
                    title: Text(
                      exp != null
                          ? 'Expiry: ${exp.year}-${exp.month.toString().padLeft(2, '0')}-${exp.day.toString().padLeft(2, '0')}'
                          : 'Select Expiry Date (Required)',
                      style: tt.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                    ),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => _pickExpiry(slot),
                  ),
                ),
              ],
            ] else ...[
              GuidedPhotoSampleIllustration(
                kind: _sampleKindFor(slot),
                height: 250,
              ),
              if (!slot.isCameraOnly) ...[
                const SizedBox(height: 12),
                Center(
                  child: TextButton(
                    onPressed: _uploading
                        ? null
                        : () => _captureSlot(slot, source: ImageSource.gallery),
                    child: const Text('Or choose from gallery'),
                  ),
                ),
              ],
            ],
          ],
        );

      case _StepReviewSubmit():
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'Review & Submit',
              style: tt.headlineSmall?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 6),
            Text(
              'Confirm your vehicle details and captured photos before submitting.',
              style: tt.bodyMedium?.copyWith(color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 18),
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: cs.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(16),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _ReviewLine(label: 'Category', value: _category.displayName),
                  _ReviewLine(
                    label: 'Vehicle',
                    value: '$_effectiveMake $_effectiveModel ($_effectiveYear)',
                  ),
                  _ReviewLine(label: 'Color', value: _effectiveColor),
                  if (_req.requiresLicensePlate)
                    _ReviewLine(
                      label: 'Plate Number',
                      value: _plateCtrl.text.trim().toUpperCase(),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 14),
            Wrap(
              spacing: 12,
              runSpacing: 12,
              children: [
                for (final slot in _req.slots)
                  if ((_uploadedUrls[slot.key] ?? '').isNotEmpty)
                    Container(
                      width: 112,
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: cs.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Column(
                        children: [
                          ClipRRect(
                            borderRadius: BorderRadius.circular(8),
                            child: _localPaths[slot.key] != null &&
                                    File(_localPaths[slot.key]!).existsSync()
                                ? Image.file(
                                    File(_localPaths[slot.key]!),
                                    height: 64,
                                    width: 96,
                                    fit: BoxFit.cover,
                                  )
                                : SizedBox(
                                    height: 64,
                                    width: 96,
                                    child: Icon(
                                      Icons.check_circle_rounded,
                                      color: cs.primary,
                                    ),
                                  ),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            _shortCaptionFor(slot),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: tt.labelSmall?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ],
                      ),
                    ),
              ],
            ),
          ],
        );
    }
  }
}

class _CategoryOptionTile extends StatelessWidget {
  final VehicleCategory category;
  final bool selected;
  final VoidCallback onTap;

  const _CategoryOptionTile({
    required this.category,
    required this.selected,
    required this.onTap,
  });

  IconData _iconFor(VehicleCategory c) => switch (c) {
        VehicleCategory.motorcycle => Icons.two_wheeler,
        VehicleCategory.tricycle => Icons.electric_rickshaw,
        VehicleCategory.car => Icons.directions_car_filled_outlined,
        VehicleCategory.van => Icons.airport_shuttle_outlined,
        VehicleCategory.truck => Icons.local_shipping_outlined,
        VehicleCategory.bicycle => Icons.pedal_bike,
      };

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    return Material(
      color: selected
          ? cs.primary.withValues(alpha: 0.16)
          : cs.surfaceContainerHighest,
      borderRadius: BorderRadius.circular(16),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Row(
            children: [
              Icon(
                _iconFor(category),
                color: selected ? cs.primary : cs.onSurfaceVariant,
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Text(
                  category.displayName,
                  style: tt.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
              Icon(
                selected ? Icons.check_circle_rounded : Icons.circle_outlined,
                color: selected ? cs.primary : cs.onSurfaceVariant,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ReviewLine extends StatelessWidget {
  final String label;
  final String value;

  const _ReviewLine({required this.label, required this.value});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        children: [
          SizedBox(
            width: 110,
            child: Text(
              label,
              style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: tt.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
    );
  }
}
