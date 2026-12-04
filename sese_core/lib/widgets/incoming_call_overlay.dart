import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../services/app_sound_service.dart';
import '../services/call/call_service_manager.dart';
import '../services/call/i_call_service.dart';
import '../services/push_notification_service.dart';
import 'in_app_call_screen.dart';
import 'user_avatar.dart';

/// Global overlay widget that listens to [CallServiceManager.incomingCallStream]
/// and presents an interactive top incoming-call invitation banner across any screen.
///
/// Features:
/// - Real-time incoming VoIP detection from Cloud Firestore signaling.
/// - Repeating ringtone audio notification until answered or dismissed.
/// - One-tap Accept that immediately transitions into [InAppCallScreen] (WebRTC/Zego).
/// - One-tap Decline that updates Firestore status to 'rejected' and silences audio.
/// - Auto-dismissal when caller cancels before the recipient answers.
class IncomingCallOverlay extends StatefulWidget {
  final Widget child;

  /// Global navigator key used to push [InAppCallScreen] when the call is accepted
  /// from outside or above the [Navigator] hierarchy (e.g. within [MaterialApp.builder]).
  static final GlobalKey<NavigatorState> navigatorKey = GlobalKey<NavigatorState>();

  /// Optional instance override for navigatorKey.
  final GlobalKey<NavigatorState>? navKey;

  const IncomingCallOverlay({
    super.key,
    required this.child,
    this.navKey,
  });

  @override
  State<IncomingCallOverlay> createState() => _IncomingCallOverlayState();
}

class _IncomingCallOverlayState extends State<IncomingCallOverlay>
    with WidgetsBindingObserver {
  final CallServiceManager _callManager = CallServiceManager.instance;
  final Set<String> _handledCallIds = {};
  StreamSubscription<CallSession?>? _incomingSub;
  StreamSubscription<CallState>? _callStateSub;
  StreamSubscription<Duration>? _callDurationSub;
  CallSession? _incomingSession;
  CallState _callState = CallState.idle;
  Duration _callDuration = Duration.zero;
  Timer? _ringTimer;
  Timer? _expiryTimer;
  bool _isAppForeground = true;
  bool _pendingCallUiRebuild = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    _isAppForeground =
        lifecycle == null || lifecycle == AppLifecycleState.resumed;
    _callState = _callManager.currentState;
    _callDuration = _callManager.currentDuration;
    _callManager.isCallUiExpanded.addListener(_onCallUiExpandedChanged);

    _callStateSub = _callManager.stateStream.listen((state) {
      if (!mounted) return;
      setState(() {
        _callState = state;
        if (state == CallState.idle || state == CallState.ended) {
          _callDuration = Duration.zero;
        }
        if (state == CallState.outgoing ||
            state == CallState.connecting ||
            state == CallState.connected ||
            state == CallState.ended) {
          if (_incomingSession != null) {
            final oldCallId = _incomingSession!.callId;
            _stopRingtone();
            _expiryTimer?.cancel();
            unawaited(PushNotificationService.cancelIncomingCallNotification(
              callId: oldCallId,
            ));
            _incomingSession = null;
          }
        }
      });
    });

    _callDurationSub = _callManager.durationStream.listen((duration) {
      if (!mounted) return;
      setState(() => _callDuration = duration);
    });

    _incomingSub = _callManager.incomingCallStream.listen((session) {
      if (!mounted) return;
      if (session != null && session.state == CallState.incoming) {
        // 1. Guard against showing calls that the user already accepted or declined
        if (_handledCallIds.contains(session.callId) ||
            _callManager.isCallTerminalOrActive(session.callId)) {
          return;
        }
        // 2. Guard against showing banner when user is actively in a call
        final activeState = _callManager.currentState;
        if (activeState == CallState.outgoing ||
            activeState == CallState.connecting ||
            activeState == CallState.connected ||
            activeState == CallState.reconnecting) {
          return;
        }
        // 3. Guard against showing expired/stale calls (> 35s old)
        if (session.isRingingExpired) {
          return;
        }

        if (_incomingSession?.callId != session.callId) {
          setState(() => _incomingSession = session);
          _startRingtone();
          _startExpiryTimer(session);
          if (_isAppForeground) {
            unawaited(PushNotificationService.cancelIncomingCallNotification(
              callId: session.callId,
            ));
          } else {
            unawaited(PushNotificationService.showIncomingCallNotification(
              callId: session.callId,
              callerId: session.callerId,
              callerName: session.callerName,
              callerAvatar: session.callerAvatar,
            ));
          }
        } else {
          // Keep the exact same single banner open and refresh caller metadata
          // smoothly (e.g. native wake hint -> authoritative Firestore doc).
          setState(() => _incomingSession = session);
        }
      } else {
        if (_incomingSession != null) {
          final oldCallId = _incomingSession!.callId;
          _stopRingtone();
          _expiryTimer?.cancel();
          unawaited(PushNotificationService.cancelIncomingCallNotification(
            callId: oldCallId,
          ));
          setState(() => _incomingSession = null);
        }
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final wasForeground = _isAppForeground;
    _isAppForeground = state == AppLifecycleState.resumed;
    if (!wasForeground && _isAppForeground) {
      // User returned to foreground: always dismiss redundant OS call
      // notifications so the single in-app banner handles Accept/Reject cleanly.
      unawaited(PushNotificationService.cancelIncomingCallNotification(
        callId: _incomingSession?.callId ?? _callManager.currentSession?.callId,
      ));
    } else if (wasForeground && !_isAppForeground && _incomingSession != null) {
      // App moved to background while call is ringing: let notification helper
      // either wake overlay or post a single fallback notification banner.
      final session = _incomingSession!;
      if (!_handledCallIds.contains(session.callId) &&
          !_callManager.isCallTerminalOrActive(session.callId)) {
        unawaited(PushNotificationService.showIncomingCallNotification(
          callId: session.callId,
          callerId: session.callerId,
          callerName: session.callerName,
          callerAvatar: session.callerAvatar,
        ));
      }
    }
  }

  void _startExpiryTimer(CallSession session) {
    _expiryTimer?.cancel();
    final elapsed = DateTime.now().difference(session.startedAt).inSeconds;
    final remainingSeconds = (35 - elapsed).clamp(1, 35);
    _expiryTimer = Timer(Duration(seconds: remainingSeconds), () {
      if (!mounted) return;
      if (_incomingSession?.callId == session.callId) {
        _declineCall();
      }
    });
  }

  void _startRingtone() {
    _ringTimer?.cancel();
    // Play initial ringtone immediately
    // ignore: discarded_futures
    AppSoundService.instance.playIncomingMessageSound();
    // Repeat every 2.5 seconds while ringing
    _ringTimer = Timer.periodic(const Duration(milliseconds: 2500), (_) {
      if (_incomingSession != null) {
        // ignore: discarded_futures
        AppSoundService.instance.playIncomingMessageSound();
      } else {
        _stopRingtone();
      }
    });
  }

  void _stopRingtone() {
    _ringTimer?.cancel();
    _ringTimer = null;
  }

  void _acceptCall() {
    final session = _incomingSession;
    if (session == null) return;
    _handledCallIds.add(session.callId);
    PushNotificationService.markCallDismissed(session.callId);
    _stopRingtone();
    _expiryTimer?.cancel();
    unawaited(PushNotificationService.cancelIncomingCallNotification(
      callId: session.callId,
    ));
    setState(() => _incomingSession = null);

    if (_callManager.isCallUiExpanded.value) {
      return;
    }

    final navState = widget.navKey?.currentState ??
        IncomingCallOverlay.navigatorKey.currentState ??
        Navigator.maybeOf(context);

    if (navState == null) {
      debugPrint('IncomingCallOverlay: Cannot push InAppCallScreen — no Navigator found.');
      return;
    }

    navState.push(
      MaterialPageRoute(
        fullscreenDialog: true,
        builder: (_) => InAppCallScreen(
          callId: session.callId,
          targetUserId: session.callerId,
          targetUserName: session.callerName,
          targetUserAvatar: session.callerAvatar,
          isIncoming: true,
          metadata: session.metadata,
        ),
      ),
    );
  }

  void _declineCall() {
    final session = _incomingSession;
    if (session == null) return;
    _handledCallIds.add(session.callId);
    PushNotificationService.markCallDismissed(session.callId);
    _stopRingtone();
    _expiryTimer?.cancel();
    unawaited(PushNotificationService.cancelIncomingCallNotification(
      callId: session.callId,
    ));
    setState(() => _incomingSession = null);
    // ignore: discarded_futures
    _callManager.rejectCall(session.callId, reason: 'declined_from_overlay');
  }

  void _onCallUiExpandedChanged() {
    if (!mounted) return;
    if (SchedulerBinding.instance.schedulerPhase == SchedulerPhase.idle) {
      setState(() {});
      return;
    }
    if (_pendingCallUiRebuild) return;
    _pendingCallUiRebuild = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _pendingCallUiRebuild = false;
      if (mounted) setState(() {});
    });
  }

  bool get _hasMinimizedActiveCall {
    final active = _callState == CallState.outgoing ||
        _callState == CallState.connecting ||
        _callState == CallState.connected ||
        _callState == CallState.reconnecting;
    return active &&
        !_callManager.isCallUiExpanded.value &&
        _callManager.currentSession != null;
  }

  String _formatDuration(Duration d) {
    final minutes = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final seconds = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return d.inHours > 0 ? '${d.inHours}:$minutes:$seconds' : '$minutes:$seconds';
  }

  String _miniBarStatusLabel() {
    switch (_callState) {
      case CallState.outgoing:
        return 'Ringing...';
      case CallState.connecting:
        return 'Connecting...';
      case CallState.reconnecting:
        return 'Reconnecting...';
      case CallState.connected:
        return _formatDuration(_callDuration);
      default:
        return 'In Call';
    }
  }

  void _expandActiveCall() {
    final session = _callManager.currentSession;
    if (session == null) return;
    final navState = widget.navKey?.currentState ??
        IncomingCallOverlay.navigatorKey.currentState ??
        Navigator.maybeOf(context);
    if (navState == null) return;

    final isCaller = session.callerId == _callManager.currentUserId;
    final peerId = isCaller ? session.receiverId : session.callerId;
    final peerName = isCaller ? session.receiverName : session.callerName;
    final peerAvatar = isCaller ? session.receiverAvatar : session.callerAvatar;

    navState.push(
      MaterialPageRoute(
        fullscreenDialog: true,
        builder: (_) => InAppCallScreen(
          callId: session.callId,
          targetUserId: peerId,
          targetUserName: peerName,
          targetUserAvatar: peerAvatar,
          isIncoming: !isCaller,
          metadata: session.metadata,
        ),
      ),
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _callManager.isCallUiExpanded.removeListener(_onCallUiExpandedChanged);
    _stopRingtone();
    _expiryTimer?.cancel();
    _incomingSub?.cancel();
    _callStateSub?.cancel();
    _callDurationSub?.cancel();
    unawaited(PushNotificationService.cancelIncomingCallNotification(
      callId: _incomingSession?.callId,
    ));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final topPadding = MediaQuery.maybePaddingOf(context)?.top ?? 0.0;
    final showIncomingBanner = _incomingSession != null &&
        !_callManager.isCallUiExpanded.value &&
        !_handledCallIds.contains(_incomingSession!.callId) &&
        _callState != CallState.outgoing &&
        _callState != CallState.connecting &&
        _callState != CallState.connected &&
        _callState != CallState.reconnecting;

    return Stack(
      children: [
        widget.child,
        if (showIncomingBanner)
          Positioned(
            top: topPadding + 8,
            left: 12,
            right: 12,
            child: Material(
              elevation: 12,
              borderRadius: BorderRadius.circular(16),
              color: const Color(0xFF0F172A), // Dark obsidian blue
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                child: Row(
                  children: [
                    // Caller profile avatar circle
                    Container(
                      padding: const EdgeInsets.all(2),
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        border: Border.all(color: Colors.greenAccent, width: 2),
                      ),
                      child: UserAvatar(
                        userId: _incomingSession!.callerId,
                        photoUrl: _incomingSession!.callerAvatar,
                        displayName: _incomingSession!.callerName,
                        radius: 21,
                        backgroundColor: const Color(0xFF1E293B),
                        foregroundColor: Colors.white,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            _incomingSession!.callerName,
                            style: const TextStyle(
                              color: Colors.white,
                              fontWeight: FontWeight.bold,
                              fontSize: 15,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          const SizedBox(height: 2),
                          const Row(
                            children: [
                              Icon(
                                Icons.wifi_calling_3_rounded,
                                color: Colors.greenAccent,
                                size: 13,
                              ),
                              SizedBox(width: 4),
                              Flexible(
                                child: Text(
                                  'Incoming voice call...',
                                  style: TextStyle(
                                    color: Colors.greenAccent,
                                    fontSize: 12,
                                    fontWeight: FontWeight.w500,
                                  ),
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    // Decline button
                    GestureDetector(
                      key: const Key('incoming_call_decline_button'),
                      onTap: _declineCall,
                      child: Container(
                        width: 42,
                        height: 42,
                        decoration: const BoxDecoration(
                          color: Color(0xFFEF4444),
                          shape: BoxShape.circle,
                        ),
                        child: const Icon(
                          Icons.call_end,
                          color: Colors.white,
                          size: 20,
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    // Accept button
                    GestureDetector(
                      key: const Key('incoming_call_accept_button'),
                      onTap: _acceptCall,
                      child: Container(
                        width: 42,
                        height: 42,
                        decoration: const BoxDecoration(
                          color: Color(0xFF10B981),
                          shape: BoxShape.circle,
                        ),
                        child: const Icon(
                          Icons.call,
                          color: Colors.white,
                          size: 20,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          )
        else if (_hasMinimizedActiveCall)
          Positioned(
            top: topPadding + 8,
            left: 12,
            right: 12,
            child: Builder(
              builder: (_) {
                final session = _callManager.currentSession;
                if (session == null) return const SizedBox.shrink();
                final isCaller =
                    session.callerId == _callManager.currentUserId;
                final peerId = isCaller ? session.receiverId : session.callerId;
                final peerName =
                    isCaller ? session.receiverName : session.callerName;
                final peerAvatar =
                    isCaller ? session.receiverAvatar : session.callerAvatar;
                final isMuted = _callManager.isMuted;
                final isSpeakerOn = _callManager.isSpeakerOn;

                // NOTE: IncomingCallOverlay mounts inside MaterialApp.builder
                // (ABOVE Navigator/Overlay). NEVER use Tooltip or IconButton
                // with `tooltip` here — Tooltip calls Overlay.of(context) and
                // crashes into ErrorWidget inside the pill Row!
                return Material(
                  key: const Key('minimized_call_pill'),
                  elevation: 10,
                  borderRadius: BorderRadius.circular(28),
                  color: const Color(0xFF0F172A),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    borderRadius: BorderRadius.circular(28),
                    onTap: _expandActiveCall,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 8,
                      ),
                      child: Row(
                        children: [
                          Stack(
                            clipBehavior: Clip.none,
                            children: [
                              UserAvatar(
                                userId: peerId,
                                photoUrl: peerAvatar,
                                displayName:
                                    peerName.isNotEmpty ? peerName : 'In Call',
                                radius: 17,
                                backgroundColor: const Color(0xFF1E293B),
                                foregroundColor: Colors.white,
                              ),
                              Positioned(
                                right: -1,
                                bottom: -1,
                                child: Container(
                                  width: 10,
                                  height: 10,
                                  decoration: BoxDecoration(
                                    shape: BoxShape.circle,
                                    color: _callState == CallState.connected
                                        ? Colors.greenAccent
                                        : Colors.amberAccent,
                                    border: Border.all(
                                      color: const Color(0xFF0F172A),
                                      width: 1.5,
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  peerName.isNotEmpty ? peerName : 'In Call',
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontWeight: FontWeight.w600,
                                    fontSize: 13,
                                  ),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                Text(
                                  '${_miniBarStatusLabel()} • Tap to expand',
                                  style: TextStyle(
                                    color: _callState == CallState.connected
                                        ? Colors.greenAccent
                                        : Colors.white70,
                                    fontSize: 11,
                                    fontWeight: FontWeight.w500,
                                  ),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 6),
                          Semantics(
                            button: true,
                            label: isMuted ? 'Unmute' : 'Mute',
                            child: GestureDetector(
                              key: const Key('minimized_call_mute_button'),
                              onTap: () async {
                                await _callManager.toggleMute(!isMuted);
                                if (mounted) setState(() {});
                              },
                              child: Container(
                                width: 34,
                                height: 34,
                                decoration: BoxDecoration(
                                  color: isMuted
                                      ? Colors.amberAccent.withValues(alpha: 0.2)
                                      : Colors.white.withValues(alpha: 0.12),
                                  shape: BoxShape.circle,
                                ),
                                child: Icon(
                                  isMuted
                                      ? Icons.mic_off_rounded
                                      : Icons.mic_rounded,
                                  color: isMuted
                                      ? Colors.amberAccent
                                      : Colors.white,
                                  size: 18,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          Semantics(
                            button: true,
                            label: isSpeakerOn ? 'Earpiece' : 'Speaker',
                            child: GestureDetector(
                              key: const Key('minimized_call_speaker_button'),
                              onTap: () async {
                                await _callManager.toggleSpeaker(!isSpeakerOn);
                                if (mounted) setState(() {});
                              },
                              child: Container(
                                width: 34,
                                height: 34,
                                decoration: BoxDecoration(
                                  color: isSpeakerOn
                                      ? Colors.cyanAccent.withValues(alpha: 0.2)
                                      : Colors.white.withValues(alpha: 0.12),
                                  shape: BoxShape.circle,
                                ),
                                child: Icon(
                                  isSpeakerOn
                                      ? Icons.volume_up_rounded
                                      : Icons.volume_down_rounded,
                                  color: isSpeakerOn
                                      ? Colors.cyanAccent
                                      : Colors.white,
                                  size: 18,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          Semantics(
                            button: true,
                            label: 'End call',
                            child: GestureDetector(
                              key: const Key('minimized_call_hangup_button'),
                              onTap: () {
                                unawaited(_callManager.endCall(
                                    reason: 'User tapped hangup from mini-bar'));
                              },
                              child: Container(
                                width: 34,
                                height: 34,
                                decoration: const BoxDecoration(
                                  color: Color(0xFFEF4444),
                                  shape: BoxShape.circle,
                                ),
                                child: const Icon(
                                  Icons.call_end_rounded,
                                  color: Colors.white,
                                  size: 18,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
      ],
    );
  }
}
