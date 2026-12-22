import 'dart:async';
import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_storage/firebase_storage.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';
import 'package:sese_core/models/sos_alert.dart';
import 'package:sese_core/services/safety_settings_service.dart';

/// Rolling chunked ambient audio recorder for active SOS alerts.
///
/// Records compressed AAC/M4A segments of `sosChunkDurationSeconds` (default 30s)
/// up to `sosMaxRecordingMinutes` (default 5 min), seamlessly rolling to the next
/// segment with zero gap and uploading each completed `.m4a` file in the background
/// to Firebase Storage at `sos_audio/{alertId}/chunk_{001}.m4a` while appending
/// metadata to `sos_alerts/{alertId}.audioClips`.
///
/// Mirrors `SosAudioRecorderService` in
/// `seseRide/seseRide/Services/SosAudioRecorderService.swift`.
class SosAudioRecorderService {
  SosAudioRecorderService._();
  static final SosAudioRecorderService instance = SosAudioRecorderService._();

  AudioRecorder? _recorder;
  Timer? _chunkTimer;
  Timer? _maxDurationTimer;

  String? _activeAlertId;
  int _chunkIndex = 0;
  int _chunkDurationSeconds = SafetySettings.defaultChunkDurationSeconds;
  DateTime? _chunkStartedAt;
  bool _isStopping = false;
  bool _isRolling = false;

  bool get isRecording => _activeAlertId != null && !_isStopping;
  String? get activeAlertId => _activeAlertId;

  /// Starts rolling ambient audio recording for [alertId] using remote
  /// [SafetySettings]. Safe to call on web (marks disabled cleanly).
  Future<void> startForAlert(String alertId) async {
    if (alertId.isEmpty) return;
    if (_activeAlertId == alertId && !_isStopping) return;

    await stopAndFinalize();

    final settings = await SafetySettingsService.instance.fetchSettings();
    if (!settings.sosAudioEnabled || kIsWeb) {
      await _updateRecordingStatus(alertId, SosAlert.audioStatusDisabled);
      return;
    }

    final recorder = AudioRecorder();
    bool hasPerm = false;
    try {
      hasPerm = await recorder.hasPermission();
    } catch (e) {
      debugPrint('[SosAudioRecorderService] permission check failed: $e');
    }

    if (!hasPerm) {
      await recorder.dispose();
      await _updateRecordingStatus(
        alertId,
        SosAlert.audioStatusPermissionDenied,
      );
      return;
    }

    _recorder = recorder;
    _activeAlertId = alertId;
    _chunkIndex = 0;
    _chunkDurationSeconds = settings.sosChunkDurationSeconds;
    _isStopping = false;
    _isRolling = false;

    await _updateRecordingStatus(alertId, SosAlert.audioStatusRecording);

    final started = await _startNextSegment(alertId);
    if (!started) {
      await stopAndFinalize();
      return;
    }

    _chunkTimer = Timer.periodic(
      Duration(seconds: _chunkDurationSeconds),
      (_) => unawaited(_rollSegment()),
    );

    _maxDurationTimer = Timer(
      Duration(minutes: settings.sosMaxRecordingMinutes),
      () => unawaited(stopAndFinalize()),
    );
  }

  /// Stops recording cleanly, uploads the final partial segment if non-empty,
  /// and sets `audioRecordingStatus = 'completed'`.
  Future<void> stopAndFinalize({String? onlyIfAlertId}) async {
    final alertId = _activeAlertId;
    if (alertId == null) return;
    if (onlyIfAlertId != null && onlyIfAlertId != alertId) return;
    if (_isStopping) return;

    _isStopping = true;
    _chunkTimer?.cancel();
    _chunkTimer = null;
    _maxDurationTimer?.cancel();
    _maxDurationTimer = null;

    final recorder = _recorder;
    final completedIndex = _chunkIndex;
    final startedAt = _chunkStartedAt;
    _activeAlertId = null;
    _recorder = null;

    if (recorder != null) {
      try {
        final path = await recorder.stop();
        if (path != null && path.isNotEmpty) {
          final elapsedSec = startedAt != null
              ? DateTime.now().difference(startedAt).inSeconds.clamp(1, 300)
              : _chunkDurationSeconds;
          unawaited(
            _uploadAndRecordChunk(
              alertId: alertId,
              chunkIndex: completedIndex,
              localPath: path,
              durationSeconds: elapsedSec,
              recordedAt: startedAt ?? DateTime.now(),
            ),
          );
        }
      } catch (e) {
        debugPrint('[SosAudioRecorderService] stop error: $e');
      } finally {
        try {
          await recorder.dispose();
        } catch (_) {}
      }
    }

    await _updateRecordingStatus(alertId, SosAlert.audioStatusCompleted);
    _isStopping = false;
  }

  Future<bool> _startNextSegment(String alertId) async {
    final recorder = _recorder;
    if (recorder == null || _activeAlertId != alertId || _isStopping) {
      return false;
    }
    try {
      final dir = await getTemporaryDirectory();
      _chunkIndex += 1;
      final padded = _chunkIndex.toString().padLeft(3, '0');
      final filePath = '${dir.path}/sos_${alertId}_chunk_$padded.m4a';
      _chunkStartedAt = DateTime.now().toUtc();

      await recorder.start(
        const RecordConfig(
          encoder: AudioEncoder.aacLc,
          bitRate: 64000,
          sampleRate: 22050,
          numChannels: 1,
        ),
        path: filePath,
      );
      return true;
    } catch (e) {
      debugPrint('[SosAudioRecorderService] start segment error: $e');
      return false;
    }
  }

  Future<void> _rollSegment() async {
    final alertId = _activeAlertId;
    final oldRecorder = _recorder;
    if (alertId == null || oldRecorder == null || _isStopping || _isRolling) {
      return;
    }
    _isRolling = true;
    try {
      final completedIndex = _chunkIndex;
      final completedStartedAt = _chunkStartedAt ?? DateTime.now().toUtc();

      // Finalize current segment and immediately start next segment so there
      // is virtually zero gap between rolling chunks.
      final finishedPath = await oldRecorder.stop();
      final elapsedSec = DateTime.now()
          .toUtc()
          .difference(completedStartedAt)
          .inSeconds
          .clamp(1, _chunkDurationSeconds + 5);

      if (_activeAlertId == alertId && !_isStopping) {
        await _startNextSegment(alertId);
      }

      if (finishedPath != null && finishedPath.isNotEmpty) {
        unawaited(
          _uploadAndRecordChunk(
            alertId: alertId,
            chunkIndex: completedIndex,
            localPath: finishedPath,
            durationSeconds: elapsedSec,
            recordedAt: completedStartedAt,
          ),
        );
      }
    } catch (e) {
      debugPrint('[SosAudioRecorderService] rollSegment error: $e');
    } finally {
      _isRolling = false;
    }
  }

  Future<void> _uploadAndRecordChunk({
    required String alertId,
    required int chunkIndex,
    required String localPath,
    required int durationSeconds,
    required DateTime recordedAt,
  }) async {
    final file = File(localPath);
    try {
      if (!await file.exists()) return;
      final size = await file.length();
      if (size <= 0) return;

      final padded = chunkIndex.toString().padLeft(3, '0');
      final storagePath = 'sos_audio/$alertId/chunk_$padded.m4a';
      final ref = FirebaseStorage.instance.ref().child(storagePath);

      await ref.putFile(
        file,
        SettableMetadata(contentType: 'audio/mp4'),
      );
      final downloadUrl = await ref.getDownloadURL();

      final clip = SosAudioClip(
        chunkIndex: chunkIndex,
        storagePath: storagePath,
        downloadUrl: downloadUrl,
        durationSeconds: durationSeconds,
        recordedAt: recordedAt,
        recordedAtIso: recordedAt.toUtc().toIso8601String(),
      );

      await FirebaseFirestore.instance
          .collection('sos_alerts')
          .doc(alertId)
          .update({
        'audioClips': FieldValue.arrayUnion([clip.toMap()]),
        'updatedAt': FieldValue.serverTimestamp(),
      });
    } catch (e) {
      debugPrint('[SosAudioRecorderService] upload chunk $chunkIndex error: $e');
    } finally {
      try {
        if (await file.exists()) {
          await file.delete();
        }
      } catch (_) {}
    }
  }

  Future<void> _updateRecordingStatus(String alertId, String status) async {
    try {
      await FirebaseFirestore.instance
          .collection('sos_alerts')
          .doc(alertId)
          .update({
        'audioRecordingStatus': status,
        'updatedAt': FieldValue.serverTimestamp(),
      });
    } catch (e) {
      debugPrint('[SosAudioRecorderService] status update error: $e');
    }
  }
}
