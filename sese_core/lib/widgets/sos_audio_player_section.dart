import 'dart:async';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';
import 'package:sese_core/models/sos_alert.dart';
import 'package:sese_core/theme/app_theme.dart';
import 'package:url_launcher/url_launcher.dart';

/// In-app Emergency Audio Recording player shared between `sese_ride`
/// (Live SOS Tracking Map) and `sese_hub` (Admin SOS Monitor).
///
/// Shows a live `"Recording ambient audio..."` badge while active, lists
/// chronological clips (`Clip 1 • 11:20 AM (0:30)`), and provides Play/Pause,
/// a progress scrubber, duration timer, and optional "Download Clip" button.
class SosAudioPlayerSection extends StatefulWidget {
  final SosAlert alert;
  final bool showDownloadButton;
  final bool mutePlayback;

  const SosAudioPlayerSection({
    super.key,
    required this.alert,
    this.showDownloadButton = false,
    this.mutePlayback = false,
  });

  @override
  State<SosAudioPlayerSection> createState() => _SosAudioPlayerSectionState();
}

class _SosAudioPlayerSectionState extends State<SosAudioPlayerSection> {
  final AudioPlayer _player = AudioPlayer();
  StreamSubscription<Duration>? _posSub;
  StreamSubscription<Duration>? _durSub;
  StreamSubscription<PlayerState>? _stateSub;

  int? _activeChunkIndex;
  PlayerState _playerState = PlayerState.stopped;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;

  @override
  void initState() {
    super.initState();
    _posSub = _player.onPositionChanged.listen((pos) {
      if (mounted) setState(() => _position = pos);
    });
    _durSub = _player.onDurationChanged.listen((dur) {
      if (mounted) setState(() => _duration = dur);
    });
    _stateSub = _player.onPlayerStateChanged.listen((st) {
      if (!mounted) return;
      setState(() {
        _playerState = st;
        if (st == PlayerState.completed) {
          _position = Duration.zero;
        }
      });
    });
  }

  @override
  void dispose() {
    _posSub?.cancel();
    _durSub?.cancel();
    _stateSub?.cancel();
    _player.dispose();
    super.dispose();
  }

  Future<void> _toggleClip(SosAudioClip clip) async {
    if (widget.mutePlayback) return;
    if (_activeChunkIndex == clip.chunkIndex) {
      if (_playerState == PlayerState.playing) {
        await _player.pause();
      } else {
        await _player.resume();
      }
      return;
    }

    setState(() {
      _activeChunkIndex = clip.chunkIndex;
      _position = Duration.zero;
      _duration = Duration(seconds: clip.durationSeconds);
    });
    try {
      await _player.stop();
      await _player.setVolume(widget.mutePlayback ? 0.0 : 1.0);
      await _player.play(UrlSource(clip.downloadUrl));
    } catch (e) {
      debugPrint('[SosAudioPlayerSection] playback error: $e');
    }
  }

  String _formatDuration(Duration d) {
    final total = d.inSeconds.clamp(0, 3599);
    final m = total ~/ 60;
    final s = (total % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  String _formatClock(DateTime? dt) {
    if (dt == null) return '';
    final local = dt.toLocal();
    final hour12 = local.hour == 0
        ? 12
        : (local.hour > 12 ? local.hour - 12 : local.hour);
    final min = local.minute.toString().padLeft(2, '0');
    final period = local.hour >= 12 ? 'PM' : 'AM';
    return '$hour12:$min $period';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final clips = widget.alert.audioClips;
    final isRecording =
        widget.alert.isActive && widget.alert.isRecordingAudio;
    final isPermDenied = widget.alert.audioRecordingStatus ==
        SosAlert.audioStatusPermissionDenied;
    final isDisabled =
        widget.alert.audioRecordingStatus == SosAlert.audioStatusDisabled;

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.65),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: cs.outlineVariant.withValues(alpha: 0.5),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(Icons.mic, size: 18, color: cs.error),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  'Emergency Audio Recording',
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              if (isRecording)
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: cs.errorContainer,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.fiber_manual_record,
                          size: 10, color: cs.error),
                      const SizedBox(width: 4),
                      Text(
                        'Recording ambient audio...',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.bold,
                          color: cs.onErrorContainer,
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
          const SizedBox(height: 8),
          if (clips.isEmpty)
            Text(
              isRecording
                  ? 'First 30-second audio segment will appear shortly...'
                  : (isPermDenied
                      ? 'Microphone permission was denied on the sender device.'
                      : (isDisabled
                          ? 'Ambient audio recording is disabled.'
                          : 'No audio clips uploaded yet.')),
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            )
          else
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 200),
              child: ListView.separated(
                shrinkWrap: true,
                itemCount: clips.length,
                separatorBuilder: (_, _) => const SizedBox(height: 6),
                itemBuilder: (context, index) {
                  final clip = clips[index];
                  final isCurrent = _activeChunkIndex == clip.chunkIndex;
                  final isPlaying =
                      isCurrent && _playerState == PlayerState.playing;
                  final totalDur = isCurrent && _duration.inMilliseconds > 0
                      ? _duration
                      : Duration(seconds: clip.durationSeconds);
                  final curPos = isCurrent ? _position : Duration.zero;
                  final maxMs = totalDur.inMilliseconds > 0
                      ? totalDur.inMilliseconds.toDouble()
                      : 1.0;
                  final curMs = curPos.inMilliseconds
                      .clamp(0, totalDur.inMilliseconds)
                      .toDouble();
                  final timeStr = _formatClock(clip.recordedAt);
                  final durStr = _formatDuration(
                    Duration(seconds: clip.durationSeconds),
                  );

                  return Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: cs.surface,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            IconButton.filledTonal(
                              visualDensity: VisualDensity.compact,
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(
                                minWidth: 34,
                                minHeight: 34,
                              ),
                              style: IconButton.styleFrom(
                                backgroundColor: isPlaying
                                    ? AppColors.seseGold
                                    : cs.surfaceContainerHighest,
                                foregroundColor: isPlaying
                                    ? Colors.black
                                    : cs.onSurface,
                              ),
                              onPressed: widget.mutePlayback
                                  ? null
                                  : () => _toggleClip(clip),
                              icon: Icon(
                                isPlaying ? Icons.pause : Icons.play_arrow,
                                size: 18,
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    'Clip ${clip.chunkIndex > 0 ? clip.chunkIndex : index + 1}'
                                    '${timeStr.isNotEmpty ? " • $timeStr" : ""}'
                                    ' ($durStr)',
                                    style: theme.textTheme.bodySmall?.copyWith(
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                  if (isCurrent)
                                    Row(
                                      children: [
                                        Text(
                                          _formatDuration(curPos),
                                          style: theme.textTheme.labelSmall,
                                        ),
                                        Expanded(
                                          child: SliderTheme(
                                            data: SliderTheme.of(context)
                                                .copyWith(
                                              trackHeight: 2.5,
                                              thumbShape:
                                                  const RoundSliderThumbShape(
                                                enabledThumbRadius: 5,
                                              ),
                                              overlayShape:
                                                  const RoundSliderOverlayShape(
                                                overlayRadius: 10,
                                              ),
                                            ),
                                            child: Slider(
                                              value: curMs,
                                              max: maxMs,
                                              activeColor: AppColors.seseGold,
                                              onChanged: (v) async {
                                                await _player.seek(
                                                  Duration(
                                                    milliseconds: v.round(),
                                                  ),
                                                );
                                              },
                                            ),
                                          ),
                                        ),
                                        Text(
                                          _formatDuration(totalDur),
                                          style: theme.textTheme.labelSmall,
                                        ),
                                      ],
                                    ),
                                ],
                              ),
                            ),
                            if (widget.showDownloadButton)
                              IconButton(
                                tooltip: 'Download Clip',
                                visualDensity: VisualDensity.compact,
                                onPressed: () async {
                                  final uri = Uri.tryParse(clip.downloadUrl);
                                  if (uri != null && await canLaunchUrl(uri)) {
                                    await launchUrl(
                                      uri,
                                      mode: LaunchMode.externalApplication,
                                    );
                                  }
                                },
                                icon: const Icon(Icons.download_rounded,
                                    size: 18),
                              ),
                          ],
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
        ],
      ),
    );
  }
}
