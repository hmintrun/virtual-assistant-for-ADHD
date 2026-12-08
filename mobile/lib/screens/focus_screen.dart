import 'dart:async';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../core/api_client.dart';
import '../core/responsive_layout.dart';
import '../core/theme.dart';
import '../models/focus_session_model.dart';
import '../models/planning_models.dart';
import '../providers/focus_provider.dart';
import '../providers/streak_provider.dart';
import '../providers/task_provider.dart';
import '../services/alarm_service.dart';
import '../services/audio_recorder_service.dart';
import '../services/focus_native_controller.dart';
import '../services/lock_screen_service.dart';
import '../services/voice_service.dart';
import '../services/voice_two_tier_service.dart';
import '../widgets/focus_stage_widgets.dart';
import '../widgets/melbel_artwork.dart';
import '../widgets/melbel_ui.dart';
import '../widgets/undo_snackbar.dart';
import 'candidate_review_screen.dart';
import 'focus_review_screens.dart';
import 'main_shell_screen.dart';
import 'task_entry_screen.dart';
import 'task_summary_screen.dart';

/// Phán đoán lựa chọn Check-in UF5 từ lời nói tiếng Việt.
String? parseCheckInVoiceOutcome(String transcript) {
  final q = transcript.trim().toLowerCase();
  if (q.isEmpty) return null;
  if (q.contains('chưa xong') ||
      q.contains('chưa hoàn thành') ||
      q.contains('dang dở') ||
      q.contains('còn thiếu') ||
      q.contains('chưa kịp')) {
    return 'incomplete';
  }
  if (q.contains('đột xuất') ||
      q.contains('việc bận') ||
      q.contains('bận rồi') ||
      q.contains('bận việc')) {
    return 'busy';
  }
  if (q.contains('bỏ qua') || q.contains('hoãn')) {
    return 'skipped';
  }
  if (q.contains('hoàn thành') ||
      q.contains('xong rồi') ||
      q.contains('đã xong') ||
      q.contains('xong hết')) {
    return 'completed';
  }
  return null;
}

/// UF3–UF4 flow for an already scheduled Session. The session comes from the
/// confirmed plan; this screen does not create or complete Tasks/Steps.
class FocusScreen extends StatefulWidget {
  const FocusScreen({super.key});

  static int _openCount = 0;

  /// Đang có FocusScreen trong cây widget → chuông hết phiên không mở chồng thêm màn.
  static bool get isOpen => _openCount > 0;

  @override
  State<FocusScreen> createState() => _FocusScreenState();
}

class _FocusScreenState extends State<FocusScreen> with WidgetsBindingObserver {
  final TextEditingController _thoughtText = TextEditingController();
  final _recordButtonKey = GlobalKey();
  FocusProvider? _observedFocus;
  String? _spokenCheckInRunId;
  bool _speakingCheckIn = false;
  Uf1VoiceRecorderService? _checkInRecorder;
  OnDeviceSpeechService? _checkInSpeech;
  TwoTierSttService? _checkInStt;
  bool _checkInListening = false;
  bool _checkInTranscribing = false;
  bool _checkInOnDeviceOnly = false;
  String? _checkInVoiceHint;

  @override
  void initState() {
    super.initState();
    FocusScreen._openCount++;
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _showOnLockScreenIfRunning(context.read<FocusProvider>());
        context.read<FocusProvider>().reportAppVisibility(foreground: true);
      }
    });
  }

  /// Chỉ màn Focus được hiện trên màn khóa (không lộ danh sách việc khi máy khóa).
  /// Có phiên đang chạy / đang chờ Check-in → bật, hạn = hết giờ + 5 phút Check-in.
  /// Không tắt ở đây: lúc mở từ chuông khi app vừa khởi động, FocusProvider có
  /// thể chưa khôi phục xong phiên — native đã tự đặt hạn 6 phút cho trường hợp đó.
  void _showOnLockScreenIfRunning(FocusProvider focus) {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    final now = DateTime.now();
    DateTime? expiresAt;
    if (focus.isActiveRun) {
      expiresAt = now
          .add(Duration(seconds: focus.remainingSeconds))
          .add(FocusNativeController.checkInDndTimeout);
    } else if (focus.awaitingCheckIn || focus.hasOpenCheckIn) {
      expiresAt = now.add(FocusNativeController.checkInDndTimeout);
    }
    if (expiresAt == null) return;
    unawaited(
        LockScreenService.instance.setVisible(true, expiresAt: expiresAt));
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _observedFocus = context.read<FocusProvider>();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      final focus = context.read<FocusProvider>();
      focus.refreshDndPermission();
      focus.handleAppResume();
      focus.reportAppVisibility(foreground: true);
      if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
        unawaited(
            AlarmService.instance.cancelFocusReturnNudge().catchError((_) {}));
      }
      if (focus.stage == FocusStage.ended) {
        focus.refreshRunCheckIn();
        unawaited(focus.checkCheckInExpiry());
      }
    } else if (state == AppLifecycleState.paused) {
      final focus = context.read<FocusProvider>();
      focus.reportAppVisibility(foreground: false);
      if (!kIsWeb &&
          defaultTargetPlatform == TargetPlatform.android &&
          focus.isActiveRun &&
          focus.stage != FocusStage.breakTime) {
        final stepTitle = focus.session?.stepTitle ?? 'Phiên tập trung';
        final remainingMinutes =
            (focus.remainingSeconds / 60).ceil().clamp(1, 999);
        unawaited(
          AlarmService.instance
              .showFocusReturnNudge(
                stepTitle: stepTitle,
                remainingMinutes: remainingMinutes,
              )
              .catchError((_) {}),
        );
      }
    }
  }

  @override
  void dispose() {
    FocusScreen._openCount--;
    // Rời màn Focus → các màn khác của app không được hiện trên màn khóa.
    if (FocusScreen._openCount == 0 &&
        !kIsWeb &&
        defaultTargetPlatform == TargetPlatform.android) {
      unawaited(LockScreenService.instance.setVisible(false));
    }
    WidgetsBinding.instance.removeObserver(this);
    _checkInStt?.cancel();
    unawaited(
        _checkInRecorder?.dispose().catchError((_) {}) ?? Future<void>.value());
    _checkInSpeech?.dispose();
    if (_observedFocus?.hasVoicePlayback == true) {
      unawaited(_observedFocus!.stopVoicePlayback().catchError((_) {}));
    }
    _thoughtText.dispose();
    super.dispose();
  }

  Future<void> _speakCheckInPrompt(
    FocusProvider focus,
    FocusSessionInfo? session,
  ) async {
    if (!mounted) return;
    setState(() => _speakingCheckIn = true);
    try {
      await focus.voicePlayback.speakCheckInPrompt(
        fallbackText: 'Bạn làm đến đâu rồi? Chọn kết quả của phiên vừa rồi.',
        kind: 'final',
        isFinalSessionOfStep: session?.isLastSessionOfStep ?? false,
        expectedOutput: session?.expectedOutput,
      );
      if (!mounted) return;
      setState(() {
        _speakingCheckIn = false;
      });
    } catch (_) {
      if (mounted) setState(() => _speakingCheckIn = false);
    }
  }

  Future<void> _replayOrStopPrompt(
    FocusProvider focus,
    FocusSessionInfo? session,
  ) async {
    if (_speakingCheckIn ||
        (focus.hasVoicePlayback && focus.voicePlayback.isSpeaking)) {
      await focus.stopVoicePlayback();
      if (mounted) setState(() => _speakingCheckIn = false);
      return;
    }
    await _speakCheckInPrompt(focus, session);
  }

  Future<void> _toggleCheckInVoice(
    FocusProvider focus,
    FocusSessionInfo session,
  ) async {
    if (_checkInTranscribing) return;
    await focus.stopVoicePlayback();
    if (mounted && _speakingCheckIn) {
      setState(() => _speakingCheckIn = false);
    }

    final useNativeRecorder = !kIsWeb &&
        defaultTargetPlatform == TargetPlatform.android &&
        !_checkInOnDeviceOnly;

    if (useNativeRecorder) {
      final recorder = _checkInRecorder ??= Uf1VoiceRecorderService();
      recorder.onAutoStopped = (rec) {
        if (mounted)
          unawaited(_transcribeCheckInRecording(focus, session, rec));
      };
      recorder.onAutoStopFailed = (error) {
        if (!mounted) return;
        final keepServer = Uf1VoiceRecorderService.shouldKeepServerVoice(error);
        setState(() {
          _checkInListening = false;
          if (!keepServer) _checkInOnDeviceOnly = true;
          _checkInVoiceHint = keepServer
              ? error.message
              : 'Chưa thu được ghi âm. Thử nói trực tiếp trên máy nhé.';
        });
      };
      if (_checkInListening) {
        setState(() => _checkInListening = false);
        try {
          final recording = await recorder.stopAndFinalize();
          if (mounted) {
            await _transcribeCheckInRecording(focus, session, recording);
          } else {
            await recorder.deleteRecording(recording.path);
          }
        } on RecorderException catch (error) {
          if (mounted) {
            final keepServer =
                Uf1VoiceRecorderService.shouldKeepServerVoice(error);
            setState(() {
              if (!keepServer) _checkInOnDeviceOnly = true;
              _checkInVoiceHint = keepServer
                  ? error.message
                  : 'Bạn có thể nói trực tiếp trên máy hoặc chọn thẻ bên dưới.';
            });
          }
        } catch (_) {
          if (mounted) {
            setState(() {
              _checkInOnDeviceOnly = true;
              _checkInVoiceHint =
                  'Bạn có thể nói trực tiếp trên máy hoặc chọn thẻ bên dưới.';
            });
          }
        }
        return;
      }

      setState(() {
        _checkInListening = true;
        _checkInVoiceHint = null;
      });
      try {
        await recorder.start(maxDuration: const Duration(seconds: 25));
      } on RecorderException catch (error) {
        if (mounted) {
          final keepServer =
              Uf1VoiceRecorderService.shouldKeepServerVoice(error);
          setState(() {
            _checkInListening = false;
            if (!keepServer) _checkInOnDeviceOnly = true;
            _checkInVoiceHint = keepServer
                ? error.message
                : 'Chuyển sang nghe trực tiếp trên máy. Chạm mic để nói lại.';
          });
        }
      } catch (_) {
        if (mounted) {
          setState(() {
            _checkInListening = false;
            _checkInOnDeviceOnly = true;
            _checkInVoiceHint =
                'Chuyển sang nghe trực tiếp trên máy. Chạm mic để nói lại.';
          });
        }
      }
      return;
    }

    final speech = _checkInSpeech ??= OnDeviceSpeechService();
    if (_checkInListening) {
      await speech.stop();
      if (mounted) setState(() => _checkInListening = false);
      return;
    }
    setState(() {
      _checkInListening = true;
      _checkInVoiceHint = null;
    });
    String lastWords = '';
    try {
      final started = await speech.start(
        onWords: (words, isFinal) {
          if (!mounted) return;
          if (words.trim().isNotEmpty) lastWords = words.trim();
          if (isFinal && _checkInListening) {
            setState(() => _checkInListening = false);
            if (lastWords.isNotEmpty) {
              unawaited(_handleCheckInTranscript(focus, session, lastWords));
            }
          }
        },
        onError: (msg) {
          if (!mounted) return;
          setState(() {
            _checkInListening = false;
            _checkInVoiceHint =
                'Chưa nhận được giọng nói ($msg). Bạn chạm chọn thẻ bên dưới nhé.';
          });
        },
        onDone: () {
          if (!mounted || !_checkInListening) return;
          setState(() => _checkInListening = false);
          if (lastWords.isNotEmpty) {
            unawaited(_handleCheckInTranscript(focus, session, lastWords));
          }
        },
      );
      if (!started && mounted) {
        setState(() {
          _checkInListening = false;
          _checkInVoiceHint =
              'Chưa bật được mic. Bạn chạm trực tiếp thẻ bên dưới nhé.';
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _checkInListening = false;
          _checkInVoiceHint =
              'Chưa bật được mic. Bạn chạm trực tiếp thẻ bên dưới nhé.';
        });
      }
    }
  }

  Future<void> _transcribeCheckInRecording(
    FocusProvider focus,
    FocusSessionInfo session,
    ThoughtRecording recording,
  ) async {
    final recorder = _checkInRecorder;
    final stt = _checkInStt ??=
        TwoTierSttService.fromVoiceService(VoiceTranscriptionService());
    setState(() {
      _checkInListening = false;
      _checkInTranscribing = true;
      _checkInVoiceHint = null;
    });
    try {
      final result = await stt.transcribeTwoTier(
        recording.path,
        recordingId: recording.path,
      );
      if (!mounted) return;
      await _handleCheckInTranscript(focus, session, result.text);
    } on SttCancelled {
      if (mounted) setState(() => _checkInVoiceHint = null);
    } on SttNeedsOnDeviceFallback catch (e) {
      if (mounted) {
        setState(() {
          _checkInOnDeviceOnly = true;
          _checkInVoiceHint = e.userMessage;
        });
      }
    } on ApiException catch (e) {
      if (mounted) setState(() => _checkInVoiceHint = e.message);
    } catch (_) {
      if (mounted) {
        setState(() => _checkInVoiceHint =
            'Chưa chuyển được lời nói. Bạn thử lại hoặc chọn thẻ nhé.');
      }
    } finally {
      if (recorder != null) {
        await recorder.deleteRecording(recording.path);
      }
      if (mounted) setState(() => _checkInTranscribing = false);
    }
  }

  Future<void> _handleCheckInTranscript(
    FocusProvider focus,
    FocusSessionInfo session,
    String transcript,
  ) async {
    final outcome = parseCheckInVoiceOutcome(transcript);
    if (outcome == null) {
      setState(() {
        _checkInVoiceHint =
            'Nghe được: "$transcript". Hãy nói "Hoàn thành", "Chưa xong", "Việc đột xuất" hoặc "Bỏ qua", hoặc chạm thẻ bên dưới.';
      });
      return;
    }
    setState(() => _checkInVoiceHint = null);
    if (outcome == 'skipped') {
      await _chooseSkip(focus);
    } else {
      await _reviewOutcome(focus, session, outcome);
    }
  }

  @override
  Widget build(BuildContext context) {
    final focus = context.watch<FocusProvider>();
    final session = focus.session;
    final runId = focus.serverRunId;
    if (focus.stage == FocusStage.ended &&
        focus.hasOpenCheckIn &&
        focus.canAnswerCheckIn &&
        runId != null &&
        runId != _spokenCheckInRunId) {
      _spokenCheckInRunId = runId;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final currentFocus = context.read<FocusProvider>();
        if (currentFocus.canAnswerCheckIn) {
          unawaited(_speakCheckInPrompt(currentFocus, session));
        }
      });
    }
    if (session == null) {
      return const Scaffold(
        appBar: MelbelAppBar(title: 'Phiên tập trung', showBack: true),
        body: Center(child: Text('Chưa có phiên được chọn.')),
      );
    }

    final pinnedFocusStage =
        focus.stage == FocusStage.active || focus.stage == FocusStage.breakTime;

    return MelbelPageBackdrop(
      showTopCloud: false,
      showBottomClouds: !pinnedFocusStage,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: pinnedFocusStage
            ? null
            : MelbelAppBar(
                title: _titleFor(focus.stage, focus.isOffline),
                showBack: focus.stage != FocusStage.recovery &&
                    focus.stage != FocusStage.saveFailed &&
                    focus.stage != FocusStage.textFallback,
                showGlobalActions: focus.stage != FocusStage.recovery &&
                    focus.stage != FocusStage.saveFailed &&
                    focus.stage != FocusStage.textFallback,
                showAccountAction: false,
                onBack: () => _leave(context, focus),
              ),
        bottomNavigationBar: pinnedFocusStage
            ? _buildPinnedFocusBar(context, focus)
            : null,
        body: SafeArea(
          top: pinnedFocusStage,
          bottom: false,
          child: pinnedFocusStage
              ? LayoutBuilder(
                  builder: (context, constraints) {
                    final maxH = constraints.maxHeight;
                    final pagePad = MelbelLayout.pageInsets(
                      context,
                      top: maxH < 600 ? 12 : 20,
                      bottom: 12,
                    ).add(const EdgeInsets.symmetric(horizontal: 12));
                    return SingleChildScrollView(
                      physics: const ClampingScrollPhysics(),
                      padding: pagePad,
                      child: ConstrainedBox(
                        constraints: BoxConstraints(
                          minHeight: (maxH - pagePad.vertical)
                              .clamp(0.0, double.infinity),
                        ),
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            if (focus.isOffline && focus.isActiveRun) ...[
                              const FocusOfflineBanner(),
                              const SizedBox(height: 14),
                            ],
                            if (focus.runCommandBusy)
                              const Padding(
                                padding: EdgeInsets.only(bottom: 10),
                                child: ClipRRect(
                                  borderRadius:
                                      BorderRadius.all(Radius.circular(99)),
                                  child: LinearProgressIndicator(
                                    minHeight: 4,
                                    semanticsLabel: 'Đang đồng bộ phiên',
                                  ),
                                ),
                              ),
                            if (focus.runError != null)
                              Padding(
                                padding: const EdgeInsets.only(bottom: 12),
                                child: FocusInfoCard(
                                  icon: Icons.info_outline_rounded,
                                  title: 'Lưu ý đồng bộ',
                                  subtitle: focus.runError!,
                                  tone: MelbelCardTone.amber,
                                ),
                              ),
                            focus.stage == FocusStage.active
                                ? _active(context, focus, session)
                                : _break(context, focus, session),
                          ],
                        ),
                      ),
                    );
                  },
                )
              : ListView(
                  padding: MelbelLayout.pageInsets(context,
                      top: MelbelMetrics.pageTop, bottom: 16),
                  children: [
                    if (focus.isOffline && focus.isActiveRun) ...[
                      const FocusOfflineBanner(),
                      const SizedBox(height: 12),
                    ],
                    if (focus.runCommandBusy)
                      const Padding(
                        padding: EdgeInsets.only(bottom: 10),
                        child: ClipRRect(
                          borderRadius: BorderRadius.all(Radius.circular(99)),
                          child: LinearProgressIndicator(
                            minHeight: 4,
                            semanticsLabel: 'Đang đồng bộ phiên',
                          ),
                        ),
                      ),
                    if (focus.runError != null)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 12),
                        child: FocusInfoCard(
                          icon: Icons.info_outline_rounded,
                          title: 'Lưu ý đồng bộ',
                          subtitle: focus.runError!,
                          tone: MelbelCardTone.amber,
                        ),
                      ),
                    if (focus.startRequiresReplan) ...[
                      Padding(
                        padding: const EdgeInsets.only(bottom: 10),
                        child: PrimaryCta(
                          label: 'Mở đề xuất xếp lại lịch',
                          icon: Icons.event_repeat_rounded,
                          onPressed: () => Navigator.of(context).push(
                            MaterialPageRoute<void>(
                              builder: (_) => ScheduleChangeReasonScreen(
                                session: session,
                                initialReason: 'missed_start',
                              ),
                            ),
                          ),
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.only(bottom: 12),
                        child: SecondaryCta(
                          label: 'Xem lịch',
                          icon: Icons.calendar_month_outlined,
                          onPressed: () => Navigator.of(context)
                              .pushReplacementNamed('/calendar'),
                        ),
                      ),
                    ],
                    AnimatedSwitcher(
                      duration: MediaQuery.disableAnimationsOf(context)
                          ? Duration.zero
                          : const Duration(milliseconds: 240),
                      switchInCurve: Curves.easeOutCubic,
                      switchOutCurve: Curves.easeInCubic,
                      transitionBuilder: (child, animation) {
                        if (MediaQuery.disableAnimationsOf(context)) {
                          return child;
                        }
                        return RepaintBoundary(
                          child: FadeTransition(
                            opacity: animation,
                            child: SlideTransition(
                              position: Tween<Offset>(
                                begin: const Offset(0, 0.025),
                                end: Offset.zero,
                              ).animate(animation),
                              child: child,
                            ),
                          ),
                        );
                      },
                      child: KeyedSubtree(
                        key: ValueKey(focus.stage),
                        child: _buildStage(context, focus, session),
                      ),
                    ),
                  ],
                ),
        ),
      ),
    );
  }

  String _titleFor(FocusStage stage, bool offline) {
    if (offline && stage == FocusStage.active) return 'Tập trung ngoại tuyến';
    switch (stage) {
      case FocusStage.reminder:
        return 'Sắp đến phiên';
      case FocusStage.lockPreview:
        return 'Thông báo phiên';
      case FocusStage.microTask:
        return 'Khởi động 2 phút';
      case FocusStage.ready:
        return 'Bắt đầu phiên';
      case FocusStage.lateStart:
        return 'Phiên đã trễ giờ';
      case FocusStage.active:
        return 'Tập trung chuyên sâu';
      case FocusStage.breakTime:
        return 'Nghỉ giữa phiên';
      case FocusStage.recovery:
        return 'Tiếp tục phiên';
      case FocusStage.thoughtSaved:
        return 'Đã cất suy nghĩ';
      case FocusStage.saveFailed:
        return 'Chưa lưu được ghi âm';
      case FocusStage.textFallback:
        return 'Ghi chú bằng văn bản';
      case FocusStage.ended:
        return 'Phiên đã dừng';
    }
  }

  Widget _buildStage(
    BuildContext context,
    FocusProvider focus,
    FocusSessionInfo session,
  ) {
    switch (focus.stage) {
      case FocusStage.reminder:
        return _reminder(context, focus, session);
      case FocusStage.lockPreview:
        return _lockPreview(context, focus, session);
      case FocusStage.microTask:
        return _microTask(context, focus, session);
      case FocusStage.ready:
        return _ready(context, focus, session);
      case FocusStage.lateStart:
        return _late(context, focus, session);
      case FocusStage.active:
        return _active(context, focus, session);
      case FocusStage.breakTime:
        return _break(context, focus, session);
      case FocusStage.recovery:
        return _recovery(context, focus, session);
      case FocusStage.thoughtSaved:
        return _thoughtSaved(context, focus, session);
      case FocusStage.saveFailed:
        return _saveFailed(context, focus, session);
      case FocusStage.textFallback:
        return _textFallback(context, focus, session);
      case FocusStage.ended:
        return _ended(context, focus, session);
    }
  }

  Widget _captureClock(BuildContext context, FocusProvider focus) => Text(
        'Còn ${formatFocusTimer(focus.remainingSeconds)} trong chặng này',
        style: Theme.of(context).textTheme.bodyMedium?.copyWith(
          color: context.melbel.onSurfaceVariant,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      );

  Widget _reminder(
    BuildContext context,
    FocusProvider focus,
    FocusSessionInfo session,
  ) {
    final palette = context.melbel;
    final text = Theme.of(context).textTheme;
    final reminderAt =
        session.scheduledStart.subtract(const Duration(minutes: 15));

    return MelbelEntrance(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          MelbelCard(
            tone: MelbelCardTone.sage,
            flatSpecShadow: true,
            borderRadius: MelbelMetrics.cardRadius,
            padding: const EdgeInsets.fromLTRB(14, 12, 12, 12),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const MelbelStatusPill(
                        label: 'Nhắc trước phiên',
                        icon: Icons.notifications_none_rounded,
                        tone: MelbelCardTone.neutral,
                      ),
                      const SizedBox(height: 8),
                      Text(
                        'Sắp đến lúc bắt đầu',
                        style: text.headlineSmall?.copyWith(
                          fontSize: 20,
                          fontWeight: FontWeight.w800,
                          color: palette.onSageSoft,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Stack(
                  clipBehavior: Clip.none,
                  alignment: Alignment.center,
                  children: [
                    Positioned(
                      top: -2,
                      right: 0,
                      child: IgnorePointer(
                        child: MelbelDoodleRays(
                          size: 16,
                          color: palette.amber,
                        ),
                      ),
                    ),
                    const MelbelMascot(
                      pose: MelbelPose.proudScarf,
                      expression: CatExpression.happy,
                      width: 68,
                      height: 60,
                      showBackdrop: false,
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          FocusSessionSummaryCard(session: session),
          if (reminderAt.isAfter(DateTime.now())) ...[
            const SizedBox(height: 10),
            FocusInfoCard(
              icon: Icons.schedule_outlined,
              title: 'Nhắc chuẩn bị lúc ${formatFocusClock(reminderAt)}',
              tone: MelbelCardTone.amber,
            ),
          ],
          const SizedBox(height: 14),
          PrimaryCta(
            label: 'Bắt đầu · ${focusMinutes(session.workSeconds)}p',
            icon: Icons.play_arrow_rounded,
            onPressed: focus.runCommandBusy ? null : focus.startRun,
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: MelbelIconObjectButton(
                  icon: Icons.spa_outlined,
                  label: 'Khởi động',
                  tooltip: 'Xem việc khởi động 2 phút',
                  tone: MelbelCardTone.sage,
                  onPressed: focus.showMicroTask,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: MelbelIconObjectButton(
                  icon: Icons.lock_outline_rounded,
                  label: 'Màn khóa',
                  tooltip: 'Xem thông báo màn khóa',
                  tone: MelbelCardTone.muted,
                  onPressed: focus.showLockPreview,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: MelbelIconObjectButton(
                  icon: Icons.fast_forward_rounded,
                  label: 'Vào ngay',
                  tooltip: 'Đến màn bắt đầu phiên',
                  tone: MelbelCardTone.amber,
                  onPressed: focus.skipMicroTask,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _lockPreview(
    BuildContext context,
    FocusProvider focus,
    FocusSessionInfo session,
  ) {
    final palette = context.melbel;
    final text = Theme.of(context).textTheme;
    final now = DateTime.now();

    return MelbelEntrance(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Align(
            alignment: Alignment.centerLeft,
            child: MelbelStatusPill(
              label: 'Bản xem trước thông báo',
              icon: Icons.lock_outline_rounded,
              tone: MelbelCardTone.muted,
            ),
          ),
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
            decoration: BoxDecoration(
              gradient: const LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [Color(0xFF281C44), Color(0xFF432D72)],
              ),
              borderRadius: BorderRadius.circular(28),
              border: Border.all(
                color: Colors.white.withValues(alpha: 0.16),
                width: 1.5,
              ),
              boxShadow: [
                BoxShadow(
                  color: const Color(0xFF1A1030).withValues(alpha: 0.28),
                  blurRadius: 18,
                  offset: const Offset(0, 8),
                ),
              ],
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Container(
                  width: 56,
                  height: 5,
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.24),
                    borderRadius: BorderRadius.circular(999),
                  ),
                ),
                const SizedBox(height: 16),
                Text(
                  formatFocusClock(now),
                  style: text.displayMedium?.copyWith(
                    fontSize: 44,
                    height: 1.05,
                    color: Colors.white,
                    fontWeight: FontWeight.w600,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  formatFocusWeekday(now),
                  textAlign: TextAlign.center,
                  style: text.bodyMedium?.copyWith(
                    color: Colors.white.withValues(alpha: 0.80),
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 18),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.16),
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(
                      color: Colors.white.withValues(alpha: 0.24),
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          const MelbelMascot(
                            width: 36,
                            height: 32,
                            showBackdrop: false,
                            expression: CatExpression.happy,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              'Melbel · Sắp đến phiên',
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: text.titleSmall?.copyWith(
                                color: Colors.white,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 3,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.white.withValues(alpha: 0.20),
                              borderRadius: BorderRadius.circular(999),
                            ),
                            child: Text(
                              '15p nữa',
                              style: text.labelSmall?.copyWith(
                                color: Colors.white,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Text(
                        session.taskTitle,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: text.titleSmall?.copyWith(
                          color: Colors.white,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        'Lúc ${formatFocusClock(session.scheduledStart)}',
                        style: text.bodySmall?.copyWith(
                          color: Colors.white.withValues(alpha: 0.92),
                        ),
                      ),
                      if (session.microTaskText.trim().isNotEmpty) ...[
                        const SizedBox(height: 2),
                        Text(
                          'Khởi động 2 phút: ${session.microTaskText}',
                          style: text.bodySmall?.copyWith(
                            color: Colors.white.withValues(alpha: 0.92),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(height: 16),
                Container(
                  width: 84,
                  height: 4,
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.30),
                    borderRadius: BorderRadius.circular(999),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          MelbelCard(
            tone: MelbelCardTone.muted,
            flatSpecShadow: true,
            borderRadius: 16,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Row(
              children: [
                Icon(
                  Icons.notifications_active_outlined,
                  size: 18,
                  color: palette.accentInk,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Nhắc 15/10/5p · được đồng bộ với lịch nhắc hệ thống trên Android.',
                    style: text.bodySmall?.copyWith(
                      color: palette.onSurfaceVariant,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          PrimaryCta(
            label: 'Quay lại chuẩn bị',
            icon: Icons.arrow_back_rounded,
            onPressed: () => focus.startSession(session),
          ),
        ],
      ),
    );
  }

  Widget _microTask(
    BuildContext context,
    FocusProvider focus,
    FocusSessionInfo session,
  ) {
    final palette = context.melbel;
    final text = Theme.of(context).textTheme;

    return MelbelEntrance(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          MelbelCard(
            tone: MelbelCardTone.amber,
            flatSpecShadow: true,
            borderRadius: MelbelMetrics.cardRadius,
            padding: const EdgeInsets.fromLTRB(14, 12, 12, 14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    const Expanded(
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: MelbelStatusPill(
                          label: '2 phút thôi',
                          icon: Icons.bolt_rounded,
                          tone: MelbelCardTone.neutral,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Stack(
                      clipBehavior: Clip.none,
                      alignment: Alignment.center,
                      children: [
                        Positioned(
                          top: -4,
                          right: 0,
                          child: IgnorePointer(
                            child: MelbelDoodleRays(
                              size: 15,
                              color: palette.amberInk,
                            ),
                          ),
                        ),
                        const MelbelMascot(
                          pose: MelbelPose.peeking,
                          expression: CatExpression.happy,
                          width: 62,
                          height: 48,
                          showBackdrop: false,
                        ),
                      ],
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  session.microTaskText,
                  style: text.headlineSmall?.copyWith(
                    fontSize: 20,
                    fontWeight: FontWeight.w800,
                    color: palette.onAmberSoft,
                  ),
                ),
              ],
            ),
          ),
          if (focus.isMicroTaskRunning) ...[
            const SizedBox(height: 10),
            MelbelCard(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      Icon(
                        Icons.timer_outlined,
                        size: 18,
                        color: palette.accentInk,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          'Thời gian khởi động',
                          style: text.titleSmall,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        formatFocusTimer(focus.microTaskRemainingSeconds),
                        style: text.titleMedium?.copyWith(
                          color: palette.accentInk,
                          fontWeight: FontWeight.w700,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  MelbelAnimatedProgressBar(
                    value: focus.microTaskProgress,
                    height: 8,
                    animateFromZeroOnMount: false,
                    semanticsLabel: 'Tiến độ khởi động 2 phút',
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 10),
          FocusSessionSummaryCard(session: session, compact: true),
          const SizedBox(height: 14),
          PrimaryCta(
            label:
                focus.isMicroTaskRunning ? 'Đang khởi động…' : 'Bắt đầu 2 phút',
            icon: focus.isMicroTaskRunning
                ? Icons.hourglass_top_rounded
                : Icons.play_arrow_rounded,
            onPressed:
                focus.isMicroTaskRunning ? null : focus.continueFromMicroTask,
          ),
          const SizedBox(height: 8),
          SecondaryCta(
            label: 'Để sau · đến phiên chính',
            onPressed: focus.skipMicroTask,
          ),
        ],
      ),
    );
  }

  Widget _ready(
    BuildContext context,
    FocusProvider focus,
    FocusSessionInfo session,
  ) {
    return MelbelEntrance(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const MelbelStatusPill(
            label: 'Phiên đã sẵn sàng',
            icon: Icons.spa_outlined,
            tone: MelbelCardTone.sage,
          ),
          const SizedBox(height: 18),
          FocusSessionSummaryCard(session: session),
          const SizedBox(height: 12),
          if (focus.supportsDnd)
            FocusInfoCard(
              icon: focus.dndPermission
                  ? Icons.do_not_disturb_on_rounded
                  : Icons.info_outline_rounded,
              title: focus.dndPermission
                  ? 'Không làm phiền: Bật'
                  : 'Chưa bật Không làm phiền',
              subtitle:
                  focus.dndPermission ? null : 'Bật sau trong Cài đặt.',
              tone: focus.dndPermission
                  ? MelbelCardTone.sage
                  : MelbelCardTone.muted,
            ),
          const SizedBox(height: 20),
          PrimaryCta(
            label: 'Bắt đầu đếm giờ ${focusMinutes(session.workSeconds)} phút',
            icon: Icons.play_arrow_rounded,
            onPressed: focus.runCommandBusy ? null : focus.startRun,
          ),
          const SizedBox(height: 10),
          SecondaryCta(
            label: 'Khởi động 2 phút',
            icon: Icons.spa_outlined,
            onPressed: focus.runCommandBusy ? null : focus.showMicroTask,
          ),
          if (focus.supportsDnd && !focus.dndPermission) ...[
            const SizedBox(height: 6),
            Center(
              child: TextButton(
                onPressed: focus.openDndSettings,
                child: const Text('Cấp quyền Không làm phiền'),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _late(
    BuildContext context,
    FocusProvider focus,
    FocusSessionInfo session,
  ) {
    final palette = context.melbel;
    final text = Theme.of(context).textTheme;

    return MelbelEntrance(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Bắt đầu khi bạn sẵn sàng',
            style: text.headlineSmall?.copyWith(color: palette.onSurface),
          ),
          const SizedBox(height: 6),
          Text(
            'Phiên này đã qua giờ bắt đầu.',
            style: text.bodyLarge?.copyWith(color: palette.onSurfaceVariant),
          ),
          const SizedBox(height: 18),
          FocusSessionSummaryCard(session: session),
          const SizedBox(height: 20),
          PrimaryCta(
            label: 'Bắt đầu phiên ngay',
            icon: Icons.play_arrow_rounded,
            onPressed: focus.runCommandBusy ? null : focus.startLateRun,
          ),
          const SizedBox(height: 6),
          Center(
            child: TextButton(
              onPressed: () => focus.startSession(session),
              child: const Text('Quay lại chuẩn bị'),
            ),
          ),
        ],
      ),
    );
  }

  Widget _flatSessionHeader(
    BuildContext context,
    FocusProvider focus,
    FocusSessionInfo session, {
    bool showDnd = false,
    bool showMascot = false,
  }) {
    final palette = context.melbel;
    final text = Theme.of(context).textTheme;
    final headerInfo = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 6,
          children: [
            if (showDnd && focus.dndApplied)
              const MelbelStatusPill(
                label: 'DND BẬT',
                icon: Icons.do_not_disturb_on_rounded,
                tone: MelbelCardTone.sage,
              ),
            MelbelStatusPill(
              label:
                  '${formatFocusClock(session.scheduledStart)} · ${focusMinutes(session.workSeconds)}p',
              icon: Icons.schedule_rounded,
              tone: MelbelCardTone.muted,
            ),
            if (session.deadline case final deadline?)
              MelbelStatusPill(
                label: 'Hạn ${formatFocusDateTime(deadline)}',
                icon: Icons.flag_outlined,
                tone: MelbelCardTone.muted,
              ),
          ],
        ),
        const SizedBox(height: 10),
        Semantics(
          header: true,
          child: Text(
            session.stepTitle,
            style: text.titleLarge?.copyWith(
              color: palette.onSurface,
              fontWeight: FontWeight.w800,
            ),
          ),
        ),
        if (session.taskTitle != session.stepTitle &&
            session.taskTitle != 'Phiên tập trung') ...[
          const SizedBox(height: 2),
          Text(
            session.taskTitle,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: text.bodyMedium?.copyWith(
              color: palette.onSurfaceVariant,
            ),
          ),
        ],
      ],
    );

    if (!showMascot) return headerInfo;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Expanded(child: headerInfo),
        const SizedBox(width: 10),
        const MelbelMascot(
          width: 52,
          height: 46,
          showBackdrop: false,
        ),
      ],
    );
  }

  Widget _buildPinnedFocusBar(BuildContext context, FocusProvider focus) {
    final palette = context.melbel;
    final text = Theme.of(context).textTheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final highContrast = MediaQuery.highContrastOf(context);
    final isBreak = focus.stage == FocusStage.breakTime;

    void goHome() {
      if (MainShellScreen.hasActiveShell) {
        MainShellScreen.returnHome(context);
      } else {
        Navigator.of(context).maybePop();
      }
    }

    Widget actionTile({
      required IconData icon,
      required String label,
      required String tooltip,
      required VoidCallback onPressed,
      Color? tint,
      Color? fill,
      int badgeCount = 0,
    }) {
      final fg = tint ?? palette.onSurfaceVariant;
      return Expanded(
        child: Tooltip(
          message: tooltip,
          child: Material(
            color: fill ?? Colors.transparent,
            borderRadius: BorderRadius.circular(18),
            child: InkWell(
              borderRadius: BorderRadius.circular(18),
              onTap: onPressed,
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 48),
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 4, vertical: 5),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(icon, size: 20, color: fg),
                          if (badgeCount > 0) ...[
                            const SizedBox(width: 4),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 1,
                              ),
                              decoration: BoxDecoration(
                                color: palette.sage,
                                borderRadius: BorderRadius.circular(999),
                              ),
                              child: Text(
                                '$badgeCount',
                                style: text.labelSmall?.copyWith(
                                  fontSize: 10.5,
                                  color: Colors.white,
                                  fontWeight: FontWeight.w800,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: 1),
                      Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                        style: text.labelSmall?.copyWith(
                          fontSize: 11.5,
                          color: fg,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    return ColoredBox(
      color: Colors.transparent,
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: palette.surface.withValues(alpha: isDark ? 0.78 : 0.88),
              borderRadius: BorderRadius.circular(22),
              border: Border.all(
                color: highContrast
                    ? palette.controlOutline
                    : palette.hairline.withValues(alpha: 0.7),
                width: highContrast ? 1.5 : 1,
              ),
            ),
            child: Padding(
              padding: const EdgeInsets.all(3),
              child: Row(
                children: [
                  actionTile(
                    icon: Icons.home_outlined,
                    label: 'Trang chủ',
                    tooltip: 'Về trang chủ',
                    onPressed: goHome,
                  ),
                  const SizedBox(width: 4),
                  actionTile(
                    icon: Icons.inbox_outlined,
                    label: isBreak ? 'Hộp suy nghĩ' : 'Suy nghĩ',
                    tooltip: 'Mở hộp suy nghĩ',
                    tint: palette.onSageSoft,
                    fill: palette.sageSoft.withValues(alpha: 0.7),
                    badgeCount: focus.thoughts.length,
                    onPressed: () => _showThoughts(context, focus),
                  ),
                  if (!isBreak) ...[
                    const SizedBox(width: 4),
                    actionTile(
                      icon: Icons.stop_circle_outlined,
                      label: 'Kết thúc',
                      tooltip: 'Kết thúc phiên sớm',
                      tint: palette.amberInk,
                      onPressed: () => _endEarly(context, focus),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _active(
    BuildContext context,
    FocusProvider focus,
    FocusSessionInfo session,
  ) {
    final palette = context.melbel;
    final text = Theme.of(context).textTheme;
    final progress = focus.progress.clamp(0.0, 1.0).toDouble();

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          session.stepTitle,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.center,
          style: text.titleSmall?.copyWith(
            fontSize: 15,
            color: palette.onSurfaceVariant,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 16),
        Center(
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              formatFocusTimer(focus.remainingSeconds),
              maxLines: 1,
              style: text.displayMedium?.copyWith(
                fontSize: 56,
                height: 1.05,
                fontWeight: FontWeight.w800,
                letterSpacing: -1.5,
                color: palette.onSurface,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
        ),
        const SizedBox(height: 20),
        MelbelAnimatedProgressBar(
          value: progress,
          height: 18,
          animateFromZeroOnMount: false,
          fillColor: palette.sage,
          trackColor: palette.sageSoft,
          semanticsLabel:
              focus.isOffline ? 'Đang tập trung · Ngoại tuyến' : 'Đang tập trung',
        ),
        if (focus.segments.length > 1) ...[
          const SizedBox(height: 14),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              for (var i = 0; i < focus.segments.length; i++) ...[
                if (i > 0) const SizedBox(width: 6),
                AnimatedContainer(
                  duration: const Duration(milliseconds: 180),
                  width: i == focus.segmentIndex ? 18 : 6,
                  height: 6,
                  decoration: BoxDecoration(
                    color: i == focus.segmentIndex
                        ? palette.sage
                        : i < focus.segmentIndex
                            ? palette.sage.withValues(alpha: 0.48)
                            : palette.sageSoft,
                    borderRadius: BorderRadius.circular(999),
                  ),
                ),
              ],
            ],
          ),
        ],
        if (focus.alarmScheduled == false) ...[
          const SizedBox(height: 12),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.notifications_off_outlined,
                size: 15,
                color: palette.amberInk,
              ),
              const SizedBox(width: 5),
              Text(
                'Chưa bật chuông',
                style: text.labelSmall?.copyWith(
                  fontSize: 13,
                  color: palette.amberInk,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ],
        const SizedBox(height: 36),
        FocusHoldToRecord(
          key: _recordButtonKey,
          isRecording: focus.isRecording,
          minimal: true,
          onStart: focus.beginRecording,
          onStop: focus.stopAndSaveThought,
          onCancel: focus.cancelRecording,
        ),
      ],
    );
  }

  Widget _break(
    BuildContext context,
    FocusProvider focus,
    FocusSessionInfo session,
  ) {
    final palette = context.melbel;
    final text = Theme.of(context).textTheme;
    final progress = focus.progress.clamp(0.0, 1.0).toDouble();

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Center(
          child: Icon(
            Icons.coffee_outlined,
            size: 24,
            color: palette.amberInk,
          ),
        ),
        const SizedBox(height: 12),
        Center(
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              formatFocusTimer(focus.remainingSeconds),
              maxLines: 1,
              style: text.displayMedium?.copyWith(
                fontSize: 56,
                height: 1.05,
                fontWeight: FontWeight.w800,
                letterSpacing: -1.5,
                color: palette.onSurface,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
        ),
        const SizedBox(height: 20),
        MelbelAnimatedProgressBar(
          value: progress,
          height: 18,
          animateFromZeroOnMount: false,
          fillColor: palette.amber,
          trackColor: palette.amberSoft,
          semanticsLabel: 'Đang nghỉ',
        ),
      ],
    );
  }

  Widget _recovery(
    BuildContext context,
    FocusProvider focus,
    FocusSessionInfo session,
  ) {
    return MelbelEntrance(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const MelbelStatusPill(
            label: 'Đã khôi phục phiên',
            icon: Icons.restore_rounded,
            tone: MelbelCardTone.sage,
          ),
          const SizedBox(height: 10),
          _flatSessionHeader(context, focus, session),
          const SizedBox(height: 14),
          FocusTimerProgressCard(
            segment: focus.currentSegment,
            index: focus.segmentIndex,
            count: focus.segments.length,
            remaining: focus.remainingSeconds,
            progress: focus.progress,
            isOffline: focus.isOffline,
          ),
          const SizedBox(height: 16),
          PrimaryCta(
            label: 'Quay lại phiên đang làm',
            icon: Icons.play_arrow_rounded,
            onPressed: focus.resumeRecoveredRun,
          ),
          const SizedBox(height: 6),
          Center(
            child: TextButton(
              onPressed: () => _showThoughts(context, focus),
              child: const Text('Mở hộp suy nghĩ đã cất'),
            ),
          ),
        ],
      ),
    );
  }

  Widget _thoughtSaved(
    BuildContext context,
    FocusProvider focus,
    FocusSessionInfo session,
  ) {
    return MelbelEntrance(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          FocusSessionSummaryCard(session: session, compact: true),
          const SizedBox(height: 14),
          _captureClock(context, focus),
          const SizedBox(height: 14),
          const FocusInfoCard(
            icon: Icons.check_circle_outline_rounded,
            title: 'Đã cất suy nghĩ',
            subtitle: 'Đã lưu trên thiết bị.',
            tone: MelbelCardTone.sage,
          ),
          if (focus.canUndoThought) ...[
            const SizedBox(height: 12),
            SecondaryCta(
              label: 'Hoàn tác trong 5 giây',
              icon: Icons.undo_rounded,
              onPressed: focus.undoLastThought,
            ),
          ],
        ],
      ),
    );
  }

  Widget _saveFailed(
    BuildContext context,
    FocusProvider focus,
    FocusSessionInfo session,
  ) {
    return MelbelEntrance(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const MelbelStatusPill(
            label: 'Phiên vẫn đang chạy',
            icon: Icons.circle,
            tone: MelbelCardTone.sage,
          ),
          const SizedBox(height: 16),
          FocusSessionSummaryCard(session: session, compact: true),
          const SizedBox(height: 14),
          FocusInfoCard(
            icon: Icons.mic_off_outlined,
            title: 'Chưa lưu được ghi âm lần ${focus.recordingAttempts}/3',
            subtitle:
                focus.lastError ?? 'Bạn có thể thử ghi lại. Đồng hồ vẫn chạy.',
            tone: MelbelCardTone.amber,
          ),
          const SizedBox(height: 20),
          FocusHoldToRecord(
            key: _recordButtonKey,
            isRecording: focus.isRecording,
            onStart: focus.retryRecording,
            onStop: focus.stopAndSaveThought,
            onCancel: focus.cancelRecording,
            label: 'Giữ để thử ghi lại',
          ),
          const SizedBox(height: 12),
          Center(
            child: TextButton(
              onPressed: focus.returnToActive,
              child: const Text('Quay lại phiên'),
            ),
          ),
        ],
      ),
    );
  }

  Widget _textFallback(
    BuildContext context,
    FocusProvider focus,
    FocusSessionInfo session,
  ) {
    return MelbelEntrance(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const MelbelStatusPill(
            label: 'Phiên vẫn đang chạy',
            icon: Icons.circle,
            tone: MelbelCardTone.sage,
          ),
          const SizedBox(height: 14),
          FocusSessionSummaryCard(session: session, compact: true),
          const SizedBox(height: 12),
          _captureClock(context, focus),
          const SizedBox(height: 14),
          const FocusInfoCard(
            icon: Icons.edit_note_outlined,
            title: 'Chưa thu được sau 3 lần',
            tone: MelbelCardTone.sage,
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _thoughtText,
            autofocus: true,
            maxLines: 1,
            textCapitalization: TextCapitalization.sentences,
            decoration: const InputDecoration(
              labelText: 'Ghi chú suy nghĩ',
              hintText: 'Gõ nhanh suy nghĩ của bạn vào đây…',
            ),
            onChanged: (_) => setState(() {}),
          ),
          const SizedBox(height: 14),
          PrimaryCta(
            label: 'Cất ghi chú',
            icon: Icons.check_rounded,
            onPressed: _thoughtText.text.trim().isEmpty
                ? null
                : () async {
                    await focus.saveTextThought(_thoughtText.text);
                    _thoughtText.clear();
                  },
          ),
          const SizedBox(height: 6),
          Center(
            child: TextButton(
              onPressed: () {
                _thoughtText.clear();
                focus.returnToActive();
              },
              child: const Text('Bỏ qua'),
            ),
          ),
        ],
      ),
    );
  }

  Widget _ended(
    BuildContext context,
    FocusProvider focus,
    FocusSessionInfo session,
  ) {
    final palette = context.melbel;
    final showVoiceDock =
        focus.canAnswerCheckIn && !focus.hasPendingCheckInResponse;
    final isSpeaking = _speakingCheckIn ||
        (focus.hasVoicePlayback && focus.voicePlayback.isSpeaking);

    return MelbelEntrance(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (focus.dndApplied) ...[
            const MelbelStatusPill(
              label: 'DND bật',
              icon: Icons.do_not_disturb_on_outlined,
              tone: MelbelCardTone.sage,
            ),
            const SizedBox(height: 8),
          ],
          ReviewHeader(
            focus.missedCheckIn
                ? 'Chưa phản hồi'
                : focus.hasOpenCheckIn
                    ? 'Bạn làm đến đâu rồi?'
                    : 'Phiên đã dừng',
            focus.missedCheckIn
                ? 'Ghi nhận kết quả khi sẵn sàng.'
                : focus.hasOpenCheckIn
                    ? 'Chọn kết quả phiên vừa rồi nhé.'
                    : null,
            expression: focus.missedCheckIn
                ? CatExpression.sleepy
                : CatExpression.neutral,
          ),
          const SizedBox(height: 10),
          ReviewSessionCard(
            session: session,
            actualSeconds: focus.actualWorkSeconds,
          ),
          if (showVoiceDock || focus.serverRunId != null) ...[
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (showVoiceDock) ...[
                  _FocusToolbarPill(
                    icon: _checkInListening
                        ? Icons.stop_rounded
                        : Icons.mic_rounded,
                    label: _checkInListening
                        ? 'Dừng'
                        : _checkInTranscribing
                            ? 'Nghe…'
                            : 'Nói',
                    tooltip: _checkInListening
                        ? 'Dừng nghe'
                        : _checkInTranscribing
                            ? 'Đang chuyển lời…'
                            : _checkInOnDeviceOnly
                                ? 'Nói trên máy để trả lời'
                                : 'Trả lời bằng giọng nói',
                    tone: _checkInListening
                        ? MelbelCardTone.amber
                        : MelbelCardTone.sage,
                    onPressed: focus.runCommandBusy || _checkInTranscribing
                        ? null
                        : () => _toggleCheckInVoice(focus, session),
                  ),
                  _FocusToolbarPill(
                    icon: isSpeaking
                        ? Icons.volume_off_rounded
                        : Icons.volume_up_rounded,
                    label: isSpeaking ? 'Dừng đọc' : 'Nghe lại',
                    tooltip: isSpeaking ? 'Dừng đọc' : 'Nghe lại',
                    tone: MelbelCardTone.muted,
                    onPressed: focus.runCommandBusy
                        ? null
                        : () => _replayOrStopPrompt(focus, session),
                  ),
                  if (_checkInTranscribing)
                    _FocusToolbarPill(
                      icon: Icons.close_rounded,
                      label: 'Hủy',
                      tooltip: 'Hủy chuyển lời',
                      tone: MelbelCardTone.muted,
                      onPressed: () => _checkInStt?.cancel(),
                    ),
                ],
                if (focus.serverRunId != null)
                  _FocusToolbarPill(
                    icon: Icons.edit_outlined,
                    label: 'Sửa giờ',
                    tooltip: 'Sửa thời gian thực tế',
                    tone: MelbelCardTone.muted,
                    onPressed: focus.runCommandBusy
                        ? null
                        : () => _openActualCorrectionSheet(focus),
                  ),
              ],
            ),
            if (showVoiceDock && _checkInVoiceHint != null) ...[
              const SizedBox(height: 8),
              Text(
                _checkInVoiceHint!,
                textAlign: TextAlign.start,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: palette.onSurfaceVariant,
                    ),
              ),
            ],
          ],
          const SizedBox(height: 12),
          if (focus.needsEndSync) ...[
            PrimaryCta(
              label: 'Đồng bộ kết thúc phiên',
              onPressed: focus.runCommandBusy ? null : focus.syncRunEnd,
            ),
            const SizedBox(height: 10),
          ],
          if (focus.canUndoSkip) ...[
            SecondaryCta(
              label: 'Hoàn tác bỏ qua',
              icon: Icons.undo_rounded,
              onPressed: focus.undoSkippedCheckIn,
            ),
            const SizedBox(height: 10),
            PrimaryCta(
              label: 'Về trang chủ',
              icon: Icons.home_outlined,
              onPressed: () =>
                  Navigator.of(context).popUntil((route) => route.isFirst),
            ),
            const SizedBox(height: 10),
          ] else if (focus.hasPendingCheckInResponse) ...[
            PrimaryCta(
              label: 'Gửi lại kết quả phiên',
              onPressed:
                  focus.runCommandBusy ? null : focus.retryCheckInResponse,
            ),
            const SizedBox(height: 10),
          ],
          if (showVoiceDock) ...[
            Row(
              children: [
                Expanded(
                  child: MelbelIconObjectButton(
                    icon: Icons.check_circle_outline_rounded,
                    label: 'Hoàn thành',
                    tooltip: 'Hoàn thành phiên',
                    tone: MelbelCardTone.success,
                    onPressed: focus.runCommandBusy
                        ? null
                        : () => _reviewOutcome(focus, session, 'completed'),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: MelbelIconObjectButton(
                    icon: Icons.timelapse_outlined,
                    label: 'Chưa xong',
                    tooltip: 'Chưa xong',
                    tone: MelbelCardTone.amber,
                    onPressed: focus.runCommandBusy
                        ? null
                        : () => _reviewOutcome(focus, session, 'incomplete'),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: MelbelIconObjectButton(
                    icon: Icons.pause_circle_outline_rounded,
                    label: 'Đột xuất',
                    tooltip: 'Việc đột xuất',
                    tone: MelbelCardTone.amber,
                    onPressed: focus.runCommandBusy
                        ? null
                        : () => _reviewOutcome(focus, session, 'busy'),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: MelbelIconObjectButton(
                    icon: Icons.skip_next_outlined,
                    label: 'Bỏ qua',
                    tooltip: 'Bỏ qua phiên',
                    tone: MelbelCardTone.neutral,
                    onPressed:
                        focus.runCommandBusy ? null : () => _chooseSkip(focus),
                  ),
                ),
              ],
            ),
          ],
          if (!focus.canAnswerCheckIn && focus.serverRunId != null) ...[
            SecondaryCta(
              label: 'Xem phương án đổi lịch',
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => ScheduleChangeReasonScreen(
                    session: session,
                    runId: focus.serverRunId,
                  ),
                ),
              ),
            ),
          ],
          if (showVoiceDock || focus.thoughts.isNotEmpty) ...[
            const SizedBox(height: 10),
            Center(
              child: Wrap(
                spacing: 8,
                runSpacing: 6,
                alignment: WrapAlignment.center,
                children: [
                  if (showVoiceDock)
                    Tooltip(
                      message: 'Nghỉ giải lao',
                      child: TextButton.icon(
                        style: TextButton.styleFrom(
                          minimumSize: const Size(48, 48),
                        ),
                        onPressed: focus.runCommandBusy
                            ? null
                            : () async {
                                await focus.restAfterCheckIn();
                                if (!context.mounted) return;
                                await Navigator.of(context).push(
                                  MaterialPageRoute<void>(
                                    builder: (_) => const FocusRestScreen(),
                                  ),
                                );
                              },
                        icon: const Icon(Icons.coffee_outlined, size: 20),
                        label: const Text('Nghỉ'),
                      ),
                    ),
                  if (focus.thoughts.isNotEmpty)
                    Tooltip(
                      message: 'Mở hộp suy nghĩ',
                      child: TextButton(
                        style: TextButton.styleFrom(
                          minimumSize: const Size(48, 48),
                        ),
                        onPressed: () => _showThoughts(context, focus),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(Icons.inbox_outlined, size: 20),
                            const SizedBox(width: 6),
                            const Text('Suy nghĩ'),
                            const SizedBox(width: 6),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 7,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: palette.sageSoft,
                                borderRadius: BorderRadius.circular(999),
                              ),
                              child: Text(
                                '${focus.thoughts.length}',
                                style: Theme.of(context)
                                    .textTheme
                                    .labelSmall
                                    ?.copyWith(
                                      color: palette.onSageSoft,
                                      fontWeight: FontWeight.w700,
                                    ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Future<void> _chooseSkip(FocusProvider focus) async {
    await focus.stopVoicePlayback();
    if (!mounted) return;
    final session = focus.session;
    if (session == null) return;
    final scope = await Navigator.of(context).push<String>(
      MaterialPageRoute(
        builder: (context) => FocusReviewPage(
          title: 'Bỏ qua phiên',
          children: [
            const ReviewHeader(
              'Bạn muốn bỏ qua thế nào?',
              'Chọn phạm vi cho phiên này.',
            ),
            ReviewSessionCard(session: session),
            for (final (label, subtitle, icon, value) in const [
              (
                'Hoãn phiên này',
                'Dời sang khung giờ trống khác.',
                Icons.schedule_rounded,
                'postpone_session',
              ),
              (
                'Bỏ qua phiên này',
                'Chỉ bỏ 1 phiên này, giữ các phiên sau.',
                Icons.skip_next_rounded,
                'skip_session',
              ),
              (
                'Bỏ toàn bộ bước',
                'Dừng bước này, không xếp lịch tiếp.',
                Icons.stop_circle_outlined,
                'skip_step',
              ),
            ])
              MelbelCard(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 12,
                ),
                onTap: () => Navigator.pop(context, value),
                child: Row(
                  children: [
                    Container(
                      width: 38,
                      height: 38,
                      decoration: BoxDecoration(
                        color: context.melbel.sageSoft,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      alignment: Alignment.center,
                      child: Icon(
                        icon,
                        size: 20,
                        color: context.melbel.accentInk,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            label,
                            style: Theme.of(context)
                                .textTheme
                                .titleSmall
                                ?.copyWith(
                                  fontWeight: FontWeight.w700,
                                  color: context.melbel.onSurface,
                                ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            subtitle,
                            style:
                                Theme.of(context).textTheme.bodySmall?.copyWith(
                                      color: context.melbel.onSurfaceVariant,
                                    ),
                          ),
                        ],
                      ),
                    ),
                    Icon(
                      Icons.chevron_right_rounded,
                      color: context.melbel.onSurfaceVariant,
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
    if (scope == null || !mounted) return;
    await focus.queueSkippedCheckIn(scope);
    if (!mounted || !focus.canUndoSkip) return;
    showMelbelUndoSnackBar(
      context,
      message: 'Đã chọn bỏ qua.',
      onUndo: focus.undoSkippedCheckIn,
    );
  }

  Future<void> _reviewOutcome(
    FocusProvider focus,
    FocusSessionInfo session,
    String outcome,
  ) async {
    await focus.stopVoicePlayback();
    if (!mounted) return;
    String? note;
    bool? stepCompleted;
    if (outcome == 'incomplete') {
      note = await Navigator.of(context).push<String>(
        MaterialPageRoute(
          builder: (_) => UnfinishedReviewScreen(session: session),
        ),
      );
      if (!mounted || note == null) return;
    }
    if (outcome == 'completed' && session.isLastSessionOfStep) {
      stepCompleted = await Navigator.of(context).push<bool>(
        MaterialPageRoute(
          builder: (context) => FocusReviewPage(
            title: 'Phiên cuối của bước',
            children: [
              const ReviewHeader(
                'Bước này đã xong chưa?',
                'Ghi nhận riêng kết quả của bước.',
              ),
              ReviewSessionCard(session: session),
              PrimaryCta(
                label: 'Đã xong bước',
                onPressed: () => Navigator.pop(context, true),
              ),
              SecondaryCta(
                label: 'Bước chưa xong',
                onPressed: () => Navigator.pop(context, false),
              ),
            ],
          ),
        ),
      );
      if (!mounted || stepCompleted == null) return;
    }
    await focus.answerCheckIn(
      outcome,
      remainingNote: note,
      stepCompleted: stepCompleted,
      preserveFocusMode: outcome == 'completed',
    );
    if (!mounted || focus.canAnswerCheckIn || focus.runError != null) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => outcome == 'completed'
            ? NextFocusActionScreen(session: session)
            : ScheduleChangeReasonScreen(
                session: session,
                runId: focus.serverRunId,
                initialReason:
                    outcome == 'busy' ? 'checkin_busy' : 'checkin_incomplete',
              ),
      ),
    );
  }

  Future<void> _leave(BuildContext context, FocusProvider focus) async {
    Navigator.of(context).pop();
  }

  Future<void> _endEarly(BuildContext context, FocusProvider focus) async {
    await focus.endEarly();
  }

  Future<void> _showThoughts(BuildContext context, FocusProvider focus) =>
      Navigator.of(context).push<void>(
        MaterialPageRoute(builder: (_) => const ThoughtInboxScreen()),
      );

  Future<void> _openActualCorrectionSheet(FocusProvider focus) async {
    final initialMinutes = (focus.actualWorkSeconds / 60).round();
    final minutesController = TextEditingController(
      text: initialMinutes.toString(),
    );
    final reasonController = TextEditingController();
    const quickReasons = [
      'Quên bấm kết thúc',
      'Xong sớm hơn dự kiến',
      'Nghỉ giữa chừng',
      'Làm thêm giờ',
    ];

    final result = await showModalBottomSheet<({int minutes, String reason})>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (sheetContext) => StatefulBuilder(
        builder: (sheetContext, setSheetState) {
          final palette = sheetContext.melbel;
          final textTheme = Theme.of(sheetContext).textTheme;
          final parsedMinutes = int.tryParse(minutesController.text.trim());
          final reasonText = reasonController.text.trim();
          final hasValidMinutes = parsedMinutes != null && parsedMinutes >= 0;
          final isValid = hasValidMinutes && reasonText.isNotEmpty;

          void nudgeMinutes(int delta) {
            final current =
                int.tryParse(minutesController.text.trim()) ?? initialMinutes;
            final next = (current + delta).clamp(0, 1440);
            minutesController.text = next.toString();
            setSheetState(() {});
          }

          return SafeArea(
            child: SingleChildScrollView(
              padding: EdgeInsets.fromLTRB(
                20,
                4,
                20,
                20 + MediaQuery.viewInsetsOf(sheetContext).bottom,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    'Sửa thời gian thực tế',
                    style: textTheme.titleLarge?.copyWith(
                      color: palette.onSurface,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'Chọn nhanh hoặc nhập số phút bạn đã làm thực tế.',
                    style: textTheme.bodySmall?.copyWith(
                      color: palette.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 14),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final delta in const [-10, -5, 5, 10])
                        ActionChip(
                          label: Text(
                            '${delta > 0 ? '+' : ''}${delta}p',
                          ),
                          onPressed: () => nudgeMinutes(delta),
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: minutesController,
                    keyboardType: TextInputType.number,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                    onChanged: (_) => setSheetState(() {}),
                    decoration: InputDecoration(
                      labelText: 'Số phút làm thực tế',
                      suffixText: 'phút',
                      errorText:
                          minutesController.text.isNotEmpty && !hasValidMinutes
                              ? 'Nhập số phút hợp lệ (>= 0).'
                              : null,
                    ),
                  ),
                  const SizedBox(height: 14),
                  Text(
                    'Lý do nhanh',
                    style: textTheme.labelMedium?.copyWith(
                      color: palette.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final preset in quickReasons)
                        ChoiceChip(
                          label: Text(preset),
                          selected: reasonText == preset,
                          onSelected: (_) {
                            reasonController.text = preset;
                            setSheetState(() {});
                          },
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: reasonController,
                    maxLines: 2,
                    textCapitalization: TextCapitalization.sentences,
                    onChanged: (_) => setSheetState(() {}),
                    decoration: const InputDecoration(
                      labelText: 'Lý do điều chỉnh',
                      hintText: 'Chọn gợi ý ở trên hoặc tự nhập ngắn gọn',
                    ),
                  ),
                  if (!isValid) ...[
                    const SizedBox(height: 8),
                    Text(
                      !hasValidMinutes
                          ? 'Nhập số phút hợp lệ (>= 0).'
                          : 'Chọn hoặc nhập lý do để lưu điều chỉnh.',
                      style: textTheme.bodySmall?.copyWith(
                        color: palette.amberInk,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                  const SizedBox(height: 16),
                  PrimaryCta(
                    label: 'Lưu điều chỉnh',
                    onPressed: isValid
                        ? () => Navigator.of(sheetContext).pop(
                              (minutes: parsedMinutes, reason: reasonText),
                            )
                        : null,
                  ),
                  const SizedBox(height: 4),
                  TextButton(
                    onPressed: () => Navigator.of(sheetContext).pop(),
                    child: const Text('Hủy'),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      minutesController.dispose();
      reasonController.dispose();
    });
    if (result == null || !mounted) return;
    final ok = await focus.submitActualCorrection(
      correctedWorkMinutes: result.minutes,
      reason: result.reason,
    );
    if (!mounted) return;
    if (ok) {
      final streak = StreakProvider.maybeOf(context, listen: false);
      if (streak != null) {
        unawaited(streak.syncFromBackend());
      }
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Đã cập nhật thời gian làm thực tế.'),
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }
}

class ThoughtInboxScreen extends StatefulWidget {
  const ThoughtInboxScreen({super.key});

  @override
  State<ThoughtInboxScreen> createState() => _ThoughtInboxScreenState();
}

class _ThoughtInboxScreenState extends State<ThoughtInboxScreen> {
  final _audioPlayer = AudioPlayer();
  final TextEditingController _quickThoughtController = TextEditingController();
  String? _playingThoughtId;
  bool _showDraft = false;
  bool _isConverting = false;
  List<PlanningDraftModel> _serverDrafts = const [];
  bool _loadingDrafts = false;
  String _inboxWhisper = 'Cất ý tưởng';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_syncAndLoadThoughts());
    });
  }

  Future<void> _syncAndLoadThoughts() async {
    final focus = context.read<FocusProvider>();
    await focus.flushOutbox();
    await focus.loadThoughts();
  }

  Future<void> _loadServerDrafts() async {
    if (!mounted) return;
    setState(() => _loadingDrafts = true);
    try {
      final drafts = await context.read<TaskProvider>().fetchOpenDrafts();
      if (mounted) setState(() => _serverDrafts = drafts);
    } catch (_) {
      // Offline or unauthenticated fallback uses the in-memory draft.
    } finally {
      if (mounted) setState(() => _loadingDrafts = false);
    }
  }

  List<PlanningDraftModel> _mergedOpenDrafts(TaskProvider task) {
    final merged = <PlanningDraftModel>[];
    final seenIds = <String>{};
    final active = task.draft;
    if (active != null && !task.planLocked) {
      merged.add(active);
      seenIds.add(active.draftId);
    }
    for (final draft in _serverDrafts) {
      if (seenIds.add(draft.draftId)) {
        merged.add(draft);
      }
    }
    return merged;
  }

  Future<void> _openServerDraftCard(
    TaskProvider task,
    PlanningDraftModel draft,
  ) async {
    if (task.isApiBusy) return;
    try {
      await task.openServerDraft(draft);
      if (!mounted) return;
      final Widget screen;
      if (task.candidate != null) {
        screen = const CandidateReviewScreen();
      } else if (draft.stage != 'collecting' ||
          draft.clarificationIssues.isNotEmpty) {
        screen = const TaskSummaryScreen();
      } else {
        screen = const TaskEntryScreen();
      }
      await Navigator.of(context).push<void>(
        MaterialPageRoute<void>(builder: (_) => screen),
      );
      if (mounted) await _loadServerDrafts();
    } catch (error) {
      if (!mounted) return;
      if (error is ApiException && error.isConfirmedDraftTransition) {
        unawaited(_loadServerDrafts());
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Bản nháp này đã được chốt thành công việc.'),
            behavior: SnackBarBehavior.floating,
          ),
        );
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('$error')),
      );
    }
  }

  Future<void> _deleteServerDraftCard(
    TaskProvider task,
    PlanningDraftModel draft,
  ) async {
    if (task.isApiBusy) return;
    try {
      await task.deleteDraftById(draft.draftId);
      if (!mounted) return;
      setState(() {
        _serverDrafts = _serverDrafts
            .where((item) => item.draftId != draft.draftId)
            .toList(growable: false);
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Đã xóa bản nháp công việc.'),
          behavior: SnackBarBehavior.floating,
        ),
      );
    } catch (error) {
      if (!mounted) return;
      if (error is ApiException && error.isConfirmedDraftTransition) {
        unawaited(_loadServerDrafts());
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Bản nháp này đã được chốt thành công việc.'),
            behavior: SnackBarBehavior.floating,
          ),
        );
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('$error')),
      );
    }
  }

  String _draftDisplayTitle(PlanningDraftModel draft, TaskProvider task) {
    if (task.draft?.draftId == draft.draftId && task.title.trim().isNotEmpty) {
      return task.title;
    }
    if (draft.title.trim().isNotEmpty) return draft.title;
    final raw = draft.rawInput?.trim() ?? '';
    return raw.isNotEmpty ? raw : 'Bản nháp chưa đặt tên';
  }

  String _draftStageLabel(PlanningDraftModel draft) {
    if (draft.candidateRef != null) return 'Đã có phương án';
    if (draft.stage == 'collecting') return 'Đang nhập thông tin';
    return 'Chờ xem lại & lên lịch';
  }

  Future<void> _submitQuickThought(FocusProvider focus) async {
    final text = _quickThoughtController.text.trim();
    if (text.isEmpty) return;
    _quickThoughtController.clear();
    await focus.saveQuickThought(text);
  }

  @override
  void dispose() {
    _audioPlayer.dispose();
    _quickThoughtController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final focus = context.watch<FocusProvider>();
    final task = context.watch<TaskProvider>();
    final palette = context.melbel;
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final highContrast = MediaQuery.highContrastOf(context);
    final openDrafts = _mergedOpenDrafts(task);
    final hasUnsavedLocalDraft =
        task.draft == null && task.title.trim().isNotEmpty && !task.planLocked;
    final now = DateTime.now();
    final todayThoughts = focus.thoughts
        .where((t) => DateUtils.isSameDay(t.createdAt.toLocal(), now))
        .toList(growable: false);
    final earlierThoughts = focus.thoughts
        .where((t) => !DateUtils.isSameDay(t.createdAt.toLocal(), now))
        .toList(growable: false);

    Widget buildThoughtSectionHeader(String label) => MelbelSectionHeader(
          label,
          icon: Icons.sticky_note_2_outlined,
          padding: const EdgeInsets.fromLTRB(2, 4, 2, 2),
        );

    Widget buildThoughtItem(ThoughtRecord thought) => FocusThoughtTile(
          thought: thought,
          isPlaying: _playingThoughtId == thought.id,
          onPlay:
              thought.audioPath == null ? null : () => _playThought(thought),
          onConvert: (!focus.isActiveRun &&
                  !focus.hasUnfinishedServerRun &&
                  !focus.awaitingCheckIn &&
                  !focus.needsEndSync &&
                  !focus.runCommandBusy &&
                  !task.hasUnconfirmedDraft &&
                  thought.serverThoughtId != null &&
                  !_isConverting &&
                  !task.isApiBusy)
              ? () => _convertThought(focus, task, thought)
              : null,
          onDelete: () async {
            if (_playingThoughtId == thought.id) {
              await _audioPlayer.stop();
              if (mounted) setState(() => _playingThoughtId = null);
            }
            await focus.deleteThought(thought);
            if (!context.mounted) return;
            showMelbelUndoSnackBar(
              context,
              message: 'Đã xóa ghi chú',
              onUndo: () => unawaited(focus.undoDeletedThought()),
            );
          },
        );

    return FocusReviewPage(
      title: 'Hộp suy nghĩ',
      children: [
        Stack(
          clipBehavior: Clip.none,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 26),
              child: MelbelCard(
                flatSpecShadow: true,
                color: palette.surface,
                borderRadius: MelbelMetrics.cardRadius,
                padding: const EdgeInsets.fromLTRB(14, 14, 12, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(right: 102),
                      child: Text(
                        _inboxWhisper.replaceAll('\n', ' '),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleMedium?.copyWith(
                          fontSize: 18,
                          height: 1.28,
                          fontWeight: FontWeight.w800,
                          color: palette.onSurface,
                        ),
                      ),
                    ),
                    const SizedBox(height: 10),
                    Container(
                      constraints: const BoxConstraints(minHeight: 50),
                      padding: const EdgeInsets.fromLTRB(14, 4, 4, 4),
                      decoration: BoxDecoration(
                        color: isDark
                            ? MelbelFinchColors.wall(true)
                            : palette.mutedSurface,
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(
                          color: highContrast
                              ? palette.controlOutline
                              : palette.hairline,
                          width: highContrast ? 1.5 : 1,
                        ),
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: TextField(
                              controller: _quickThoughtController,
                              style: theme.textTheme.bodyMedium?.copyWith(
                                fontSize: 17.5,
                                color: palette.onSurface,
                              ),
                              textInputAction: TextInputAction.send,
                              onSubmitted: (_) =>
                                  unawaited(_submitQuickThought(focus)),
                              decoration: InputDecoration(
                                hintText: 'Ghi nhanh ý tưởng…',
                                hintStyle: theme.textTheme.bodyMedium?.copyWith(
                                  fontSize: 16,
                                  color: palette.onSurfaceVariant,
                                ),
                                border: InputBorder.none,
                                enabledBorder: InputBorder.none,
                                focusedBorder: InputBorder.none,
                                filled: false,
                                isDense: true,
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          IconButton(
                            tooltip: 'Cất suy nghĩ',
                            constraints: const BoxConstraints(
                              minWidth: 44,
                              minHeight: 44,
                            ),
                            padding: EdgeInsets.zero,
                            onPressed: () =>
                                unawaited(_submitQuickThought(focus)),
                            icon: Container(
                              width: 40,
                              height: 40,
                              decoration: BoxDecoration(
                                color: palette.sage,
                                borderRadius: BorderRadius.circular(13),
                              ),
                              alignment: Alignment.center,
                              child: Icon(
                                Icons.add_rounded,
                                color: palette.onSage,
                                size: 22,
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
            Positioned(
              top: 0,
              right: 12,
              child: SizedBox(
                width: 104,
                height: 74,
                child: Stack(
                  clipBehavior: Clip.none,
                  alignment: Alignment.bottomCenter,
                  children: [
                    Positioned.fill(
                      child: IgnorePointer(
                        child: RepaintBoundary(
                          child: CustomPaint(
                            painter: _InboxBoxBackdropPainter(isDark: isDark),
                          ),
                        ),
                      ),
                    ),
                    Positioned(
                      bottom: 14,
                      child: MelbelMascot(
                        pose: MelbelPose.boxPeek,
                        width: 58,
                        height: 48,
                        showBackdrop: false,
                        onPetted: (whisper) =>
                            setState(() => _inboxWhisper = whisper),
                      ),
                    ),
                    Positioned.fill(
                      child: IgnorePointer(
                        child: RepaintBoundary(
                          child: CustomPaint(
                            painter: _InboxBoxFrontPainter(isDark: isDark),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
        MelbelMorphSegmentedControl<bool>(
          options: const [
            (value: true, label: 'Việc nháp', icon: Icons.edit_note_rounded),
            (value: false, label: 'Đã cất', icon: Icons.check_rounded),
          ],
          selected: _showDraft,
          onChanged: (value) {
            setState(() => _showDraft = value);
            if (value) unawaited(_loadServerDrafts());
          },
        ),
        if (_showDraft &&
            _loadingDrafts &&
            !hasUnsavedLocalDraft &&
            openDrafts.isEmpty)
          const ClipRRect(
            borderRadius: BorderRadius.all(Radius.circular(999)),
            child: LinearProgressIndicator(minHeight: 4),
          ),
        if (_showDraft && hasUnsavedLocalDraft) ...[
          _FlatDraftRow(
            title: task.title,
            subtitle: Text(
              'Đang soạn thảo · ${task.formatDeadline(task.deadline)}',
            ),
            onDelete: task.isApiBusy
                ? null
                : () async {
                    try {
                      await task.deleteCurrentDraft();
                      if (!context.mounted) return;
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text('Đã xóa bản nháp công việc.'),
                          behavior: SnackBarBehavior.floating,
                        ),
                      );
                    } catch (error) {
                      if (!context.mounted) return;
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(content: Text('$error')),
                      );
                    }
                  },
            onTap: () => Navigator.of(context)
                .push(
              MaterialPageRoute<void>(
                builder: (_) => const TaskEntryScreen(),
              ),
            )
                .whenComplete(() {
              if (mounted) unawaited(_loadServerDrafts());
            }),
          ),
          const MelbelFlatDivider(indent: 52),
        ],
        if (_showDraft && openDrafts.isNotEmpty) ...[
          for (var i = 0; i < openDrafts.length; i++) ...[
            if (i > 0) const MelbelFlatDivider(indent: 52),
            _FlatDraftRow(
              title: _draftDisplayTitle(openDrafts[i], task),
              subtitle: Align(
                alignment: Alignment.centerLeft,
                child: Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: MelbelStatusPill(
                    label: _draftStageLabel(openDrafts[i]),
                    tone: openDrafts[i].canPlan
                        ? MelbelCardTone.sage
                        : MelbelCardTone.amber,
                  ),
                ),
              ),
              onDelete: task.isApiBusy
                  ? null
                  : () => _deleteServerDraftCard(task, openDrafts[i]),
              onTap: task.isApiBusy
                  ? null
                  : () => _openServerDraftCard(task, openDrafts[i]),
            ),
          ],
          const MelbelFlatDivider(),
        ],
        if (_showDraft &&
            !hasUnsavedLocalDraft &&
            openDrafts.isEmpty &&
            !_loadingDrafts)
          MelbelCard(
            borderRadius: MelbelMetrics.cardRadius,
            tone: MelbelCardTone.muted,
            padding: const EdgeInsets.all(12),
            child: Row(
              children: [
                const MelbelArtwork(
                  asset: MelbelAssets.summaryColorSwatches,
                  width: 56,
                  height: 60,
                  semanticLabel: 'Chưa có công việc nháp',
                ),
                const SizedBox(width: 12),
                const Expanded(child: Text('Chưa có bản nháp.')),
              ],
            ),
          ),
        if (!_showDraft && focus.thoughts.isEmpty)
          MelbelCard(
            borderRadius: MelbelMetrics.cardRadius,
            tone: MelbelCardTone.muted,
            padding: const EdgeInsets.all(12),
            child: Row(
              children: [
                const MelbelArtwork(
                  asset: MelbelAssets.summaryTargetChecklist,
                  width: 60,
                  height: 52,
                  semanticLabel: 'Cất ý tưởng mới',
                ),
                const SizedBox(width: 12),
                const Expanded(
                  child: Text(
                    'Chưa có ý tưởng.',
                    textAlign: TextAlign.start,
                  ),
                ),
              ],
            ),
          ),
        if (!_showDraft && todayThoughts.isNotEmpty) ...[
          buildThoughtSectionHeader('Hôm nay'),
          for (final thought in todayThoughts) buildThoughtItem(thought),
        ],
        if (!_showDraft && earlierThoughts.isNotEmpty) ...[
          buildThoughtSectionHeader('Trước đó'),
          for (final thought in earlierThoughts) buildThoughtItem(thought),
        ],
        if (!_showDraft)
          IgnorePointer(
            child: SizedBox(
              height: 54,
              child: RepaintBoundary(
                child: CustomPaint(
                  painter: _InboxPaperPlanePainter(isDark: isDark),
                ),
              ),
            ),
          ),
      ],
    );
  }

  Future<void> _convertThought(
    FocusProvider focus,
    TaskProvider task,
    ThoughtRecord thought,
  ) async {
    final text = await Navigator.of(context).push<String>(
      MaterialPageRoute(
        builder: (_) => _ThoughtDraftEntry(
          initialText: thought.text ?? '',
          transcribe: thought.localAudioPath == null
              ? null
              : (stt) => focus.transcribeThought(thought, stt: stt),
        ),
      ),
    );
    if (!mounted ||
        text == null ||
        task.isApiBusy ||
        task.hasUnconfirmedDraft) {
      return;
    }
    setState(() => _isConverting = true);
    try {
      final draft = await focus.convertThoughtToDraft(thought, text);
      if (!mounted) return;
      try {
        await task.analyzeThoughtDraft(draft);
      } catch (_) {
        if (!mounted || task.draft?.draftId != draft.draftId) rethrow;
        task.clearApiError();
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Đã chuyển thành bản nháp. Bạn có thể kiểm tra và phân tích lại sau.',
            ),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
      if (!mounted) return;
      await Navigator.of(context).push<void>(
        MaterialPageRoute(builder: (_) => const TaskSummaryScreen()),
      );
      if (mounted) unawaited(_loadServerDrafts());
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(error.toString())),
        );
      }
    } finally {
      if (mounted) setState(() => _isConverting = false);
    }
  }

  Future<void> _playThought(ThoughtRecord thought) async {
    final path = thought.audioPath;
    if (path == null) return;
    try {
      if (_playingThoughtId == thought.id) {
        await _audioPlayer.stop();
        setState(() => _playingThoughtId = null);
      } else {
        setState(() => _playingThoughtId = thought.id);
        if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
          try {
            await _audioPlayer.setAudioContext(AudioContext(
              android: const AudioContextAndroid(
                isSpeakerphoneOn: false,
                stayAwake: false,
                contentType: AndroidContentType.speech,
                usageType: AndroidUsageType.assistanceAccessibility,
                audioFocus: AndroidAudioFocus.gainTransientMayDuck,
              ),
            ));
          } catch (_) {}
        }
        await _audioPlayer.play(DeviceFileSource(path));
        _audioPlayer.onPlayerComplete.first.then((_) {
          if (mounted) setState(() => _playingThoughtId = null);
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() => _playingThoughtId = null);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Chưa phát được tệp ghi âm này.')),
        );
      }
    }
  }
}

class _ThoughtDraftEntry extends StatefulWidget {
  const _ThoughtDraftEntry({required this.initialText, this.transcribe});
  final String initialText;
  final Future<String> Function(TwoTierSttService stt)? transcribe;

  @override
  State<_ThoughtDraftEntry> createState() => _ThoughtDraftEntryState();
}

class _ThoughtDraftEntryState extends State<_ThoughtDraftEntry> {
  late final _text = TextEditingController(text: widget.initialText);
  final TwoTierSttService _stt =
      TwoTierSttService.fromVoiceService(VoiceTranscriptionService());
  OnDeviceSpeechService? _speech;
  bool _transcribing = false;
  bool _listeningFallback = false;
  bool _showOnDeviceMic = false;
  String? _hint;
  String _melbelWhisper = 'Biến thành việc nhé!';

  void _appendQuickTag(String tag) {
    final current = _text.text.trim();
    if (current.toLowerCase().contains(tag.toLowerCase())) return;
    final cleanCurrent = current.replaceFirst(RegExp(r'[,;\s]+$'), '');
    final next = cleanCurrent.isEmpty ? tag : '$cleanCurrent, $tag';
    _text.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: next.length),
    );
    setState(() {});
  }

  Future<void> _transcribe() async {
    setState(() {
      _transcribing = true;
      _hint = null;
    });
    try {
      final text = await widget.transcribe!(_stt);
      if (mounted) _text.text = text;
    } on SttCancelled {
      if (mounted) setState(() => _hint = null);
    } on SttNeedsOnDeviceFallback catch (e) {
      if (mounted) {
        setState(() {
          _showOnDeviceMic = true;
          _hint = e.userMessage;
        });
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Chưa chuyển được ghi âm. Bạn có thể nhập chữ.'),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _transcribing = false);
    }
  }

  Future<void> _toggleOnDeviceMic() async {
    final speech = _speech ??= OnDeviceSpeechService();
    if (_listeningFallback) {
      await speech.stop();
      if (mounted) setState(() => _listeningFallback = false);
      return;
    }
    setState(() {
      _listeningFallback = true;
      _hint = null;
    });
    try {
      final started = await speech.start(
        onWords: (words, isFinal) {
          if (!mounted) return;
          if (words.trim().isNotEmpty) _text.text = words;
          if (isFinal) setState(() => _listeningFallback = false);
        },
        onError: (_) {
          if (mounted) {
            setState(() {
              _listeningFallback = false;
              _hint = 'Chưa nhận được giọng nói. Bạn có thể nhập chữ bên dưới.';
            });
          }
        },
        onDone: () {
          if (mounted) setState(() => _listeningFallback = false);
        },
      );
      if (!started && mounted) {
        setState(() {
          _listeningFallback = false;
          _hint = 'Chưa bật được mic trên máy. Bạn có thể nhập chữ bên dưới.';
        });
      }
    } catch (_) {
      if (mounted) setState(() => _listeningFallback = false);
    }
  }

  @override
  void dispose() {
    _stt.cancel();
    _speech?.dispose();
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final textTheme = Theme.of(context).textTheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final (stickerBg, stickerFg) =
        MelbelFinchColors.stickerPair(1, isDark: isDark);

    Widget stepPreviewItem({
      required int index,
      required IconData icon,
      required String label,
    }) {
      final (bg, fg) = MelbelFinchColors.stickerPair(index, isDark: isDark);
      return Expanded(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            MelbelStickerBadge(
              icon: icon,
              backgroundColor: bg,
              iconColor: fg,
              size: 34,
            ),
            const SizedBox(height: 5),
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: textTheme.labelMedium?.copyWith(
                color: palette.onSurface,
                fontWeight: FontWeight.w700,
              ),
            ),
          ],
        ),
      );
    }

    return FocusReviewPage(
      title: 'Tạo việc từ suy nghĩ',
      children: [
        MelbelChatBlock(
          senderLabel: 'Melbel',
          message: _melbelWhisper,
          tone: MelbelCardTone.sage,
          onPetted: (whisper) => setState(() => _melbelWhisper = whisper),
        ),
        if (widget.transcribe != null)
          Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              SecondaryCta(
                label: _transcribing
                    ? 'Đang chuyển…'
                    : 'Chuyển ghi âm thành chữ',
                onPressed: _transcribing ? null : _transcribe,
              ),
              if (_transcribing)
                TextButton(
                  onPressed: _stt.cancel,
                  child: const Text('Hủy'),
                ),
            ],
          ),
        if (_showOnDeviceMic)
          SecondaryCta(
            label: _listeningFallback
                ? 'Dừng nói trên máy'
                : 'Nói lại bằng mic trên máy',
            icon: _listeningFallback ? Icons.stop_rounded : Icons.mic_rounded,
            onPressed: _transcribing ? null : _toggleOnDeviceMic,
          ),
        if (_hint != null)
          Text(
            _hint!,
            style: textTheme.bodySmall?.copyWith(
              color: palette.onSurfaceVariant,
            ),
          ),
        MelbelCard(
          flatSpecShadow: true,
          color: palette.surface,
          borderRadius: MelbelMetrics.cardRadius,
          padding: EdgeInsets.zero,
          child: IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Container(
                  width: 4.5,
                  color: palette.sage,
                ),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(12, 12, 12, 12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            MelbelStickerBadge(
                              icon: Icons.lightbulb_outline_rounded,
                              backgroundColor: stickerBg,
                              iconColor: stickerFg,
                              size: 34,
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                'Suy nghĩ',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: textTheme.titleSmall?.copyWith(
                                  color: palette.onSurface,
                                  fontWeight: FontWeight.w800,
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            const MelbelArtwork(
                              asset: MelbelAssets.summaryColorSwatches,
                              width: 32,
                              height: 32,
                              semanticLabel: 'Ý tưởng công việc',
                            ),
                          ],
                        ),
                        const SizedBox(height: 10),
                        TextField(
                          enabled: !_transcribing,
                          controller: _text,
                          minLines: 2,
                          maxLines: 5,
                          onChanged: (_) => setState(() {}),
                          decoration: const InputDecoration(
                            labelText: 'Nội dung công việc',
                            hintText: 'VD: Sửa slide trước 18:00 mai',
                          ),
                        ),
                        const SizedBox(height: 10),
                        Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          children: [
                            for (final chip in const [
                              ('+ Hôm nay', 'hạn hôm nay'),
                              ('+ Ngày mai', 'hạn ngày mai'),
                              ('+ 25 phút', '25 phút'),
                              ('+ 1 tiếng', '1 tiếng'),
                            ])
                              ActionChip(
                                label: Text(chip.$1),
                                backgroundColor: palette.sageSoft,
                                side: BorderSide(
                                  color: palette.sage.withValues(alpha: 0.28),
                                ),
                                labelStyle: textTheme.labelMedium?.copyWith(
                                  color: palette.onSageSoft,
                                  fontWeight: FontWeight.w700,
                                ),
                                onPressed: _transcribing
                                    ? null
                                    : () => _appendQuickTag(chip.$2),
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        PrimaryCta(
          label: 'Tạo bản nháp',
          icon: Icons.auto_awesome_rounded,
          onPressed: _transcribing || _text.text.trim().isEmpty
              ? null
              : () => Navigator.pop(context, _text.text.trim()),
        ),
        MelbelCard(
          tone: MelbelCardTone.muted,
          flatSpecShadow: true,
          borderRadius: MelbelMetrics.cardRadius,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
          child: Row(
            children: [
              stepPreviewItem(
                index: 1,
                icon: Icons.lightbulb_outline_rounded,
                label: 'Ý nghĩ',
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: Icon(
                  Icons.arrow_forward_rounded,
                  size: 16,
                  color: palette.onSurfaceVariant,
                ),
              ),
              stepPreviewItem(
                index: 0,
                icon: Icons.auto_awesome_rounded,
                label: 'Chia bước',
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: Icon(
                  Icons.arrow_forward_rounded,
                  size: 16,
                  color: palette.onSurfaceVariant,
                ),
              ),
              stepPreviewItem(
                index: 2,
                icon: Icons.calendar_today_outlined,
                label: 'Lên lịch',
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _FocusToolbarPill extends StatelessWidget {
  const _FocusToolbarPill({
    required this.icon,
    required this.label,
    required this.tooltip,
    this.tone = MelbelCardTone.muted,
    this.onPressed,
  });

  final IconData icon;
  final String label;
  final String tooltip;
  final MelbelCardTone tone;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final text = Theme.of(context).textTheme;
    final (bg, fg, borderColor) = switch (tone) {
      MelbelCardTone.sage => (
          palette.sageSoft,
          palette.onSageSoft,
          palette.sage.withValues(alpha: 0.28),
        ),
      MelbelCardTone.amber => (
          palette.amberSoft,
          palette.onAmberSoft,
          palette.amber.withValues(alpha: 0.34),
        ),
      MelbelCardTone.neutral => (
          palette.surface,
          palette.onSurface,
          palette.hairline,
        ),
      _ => (
          palette.mutedSurface,
          palette.onSurface,
          palette.hairline,
        ),
    };
    final effectiveFg = onPressed == null ? palette.onSurfaceVariant : fg;

    return Tooltip(
      message: tooltip,
      child: Material(
        color: bg,
        shape: StadiumBorder(side: BorderSide(color: borderColor)),
        child: InkWell(
          customBorder: const StadiumBorder(),
          onTap: onPressed,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 48, minWidth: 48),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(icon, size: 19, color: effectiveFg),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: text.labelLarge?.copyWith(
                        fontWeight: FontWeight.w700,
                        color: effectiveFg,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _FlatDraftRow extends StatelessWidget {
  const _FlatDraftRow({
    required this.title,
    required this.subtitle,
    required this.onDelete,
    required this.onTap,
  });

  final String title;
  final Widget subtitle;
  final VoidCallback? onDelete;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    return Material(
      color: Colors.transparent,
      child: ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
        leading: Container(
          width: 40,
          height: 40,
          decoration: BoxDecoration(
            color: palette.sageSoft,
            borderRadius: BorderRadius.circular(14),
          ),
          child: Icon(Icons.edit_note_rounded, color: palette.sage),
        ),
        title: Text(
          title,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: Theme.of(context)
              .textTheme
              .titleSmall
              ?.copyWith(fontWeight: FontWeight.w700),
        ),
        subtitle: subtitle,
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            IconButton(
              tooltip: 'Xóa bản nháp',
              constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
              padding: EdgeInsets.zero,
              onPressed: onDelete,
              icon: const Icon(Icons.delete_outline_rounded),
            ),
            Icon(Icons.chevron_right_rounded, color: palette.onSurfaceVariant),
          ],
        ),
        onTap: onTap,
      ),
    );
  }
}

class _InboxBoxBackdropPainter extends CustomPainter {
  const _InboxBoxBackdropPainter({required this.isDark});
  final bool isDark;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.width / 142.0, size.height / 110.0);
    const w = 142.0;
    const h = 110.0;
    final cloudPaint = Paint()
      ..color = isDark
          ? const Color(0xFF392E54).withValues(alpha: 0.72)
          : const Color(0xFFE3D7F8).withValues(alpha: 0.85);
    canvas.drawCircle(const Offset(w * 0.22, h * 0.80), 14, cloudPaint);
    canvas.drawCircle(const Offset(w * 0.78, h * 0.80), 14, cloudPaint);
    canvas.drawCircle(const Offset(w * 0.50, h * 0.82), 16, cloudPaint);

    // Inner shadow cavity of the box behind Melbel
    final innerBox = Paint()
      ..color = isDark ? const Color(0xFF281D3E) : const Color(0xFF9F7FE3);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(
          center: const Offset(w * 0.5, h * 0.62),
          width: 68,
          height: 20,
        ),
        const Radius.circular(6),
      ),
      innerBox,
    );

    // Sticky note tabs + pencil peeking out of the idea box
    final noteYellow = Paint()
      ..color = isDark ? const Color(0xFFDDB661) : const Color(0xFFF6C94E);
    final noteLavender = Paint()
      ..color = isDark ? const Color(0xFF8C73C7) : const Color(0xFFD8C2FA);
    canvas.save();
    canvas.translate(w * 0.27, h * 0.44);
    canvas.rotate(-0.22);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        const Rect.fromLTWH(-7, -11, 14, 18),
        const Radius.circular(3),
      ),
      noteYellow,
    );
    canvas.restore();

    canvas.save();
    canvas.translate(w * 0.75, h * 0.48);
    canvas.rotate(0.24);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        const Rect.fromLTWH(-6, -12, 12, 18),
        const Radius.circular(3),
      ),
      noteLavender,
    );
    canvas.restore();
    canvas.restore();
  }

  @override
  bool shouldRepaint(_InboxBoxBackdropPainter oldDelegate) =>
      oldDelegate.isDark != isDark;
}

class _InboxBoxFrontPainter extends CustomPainter {
  const _InboxBoxFrontPainter({required this.isDark});
  final bool isDark;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.width / 142.0, size.height / 110.0);
    const w = 142.0;
    const h = 110.0;
    final frontColor = Paint()
      ..color = isDark ? const Color(0xFF6D51A8) : const Color(0xFFC3A3F5);
    final flapColor = Paint()
      ..color = isDark ? const Color(0xFF553C87) : const Color(0xFFAC87EA);
    final lipHighlight = Paint()
      ..color = isDark ? const Color(0xFF8C6EC9) : const Color(0xFFDDC8FC)
      ..strokeWidth = 1.6
      ..style = PaintingStyle.stroke;
    final sparkColor = Paint()
      ..color = isDark ? const Color(0xFFF3CA52) : const Color(0xFFF3B52E)
      ..strokeWidth = 2.0
      ..strokeCap = StrokeCap.round
      ..style = PaintingStyle.stroke;

    // Box front body covering Melbel's lower waist
    final boxRect = RRect.fromRectAndRadius(
      const Rect.fromLTWH(w * 0.5 - 34, h - 30, 68, 24),
      const Radius.circular(6),
    );
    canvas.drawRRect(boxRect, frontColor);
    canvas.drawLine(
      const Offset(w * 0.5 - 32, h - 30),
      const Offset(w * 0.5 + 32, h - 30),
      lipHighlight,
    );

    // Left/right open flaps
    final leftFlap = Path()
      ..moveTo(w * 0.5 - 34, h - 29)
      ..lineTo(w * 0.5 - 45, h - 20)
      ..lineTo(w * 0.5 - 34, h - 13)
      ..close();
    canvas.drawPath(leftFlap, flapColor);

    final rightFlap = Path()
      ..moveTo(w * 0.5 + 34, h - 29)
      ..lineTo(w * 0.5 + 45, h - 20)
      ..lineTo(w * 0.5 + 34, h - 13)
      ..close();
    canvas.drawPath(rightFlap, flapColor);

    // Cute cream label patch centered on box front
    final patchPaint = Paint()
      ..color = isDark ? const Color(0xFF3E2D5B) : const Color(0xFFFFF5DC);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        const Rect.fromLTWH(w * 0.5 - 14, h - 23, 28, 10),
        const Radius.circular(4),
      ),
      patchPaint,
    );

    // Mini 4-point star + cheerful gold sparks above right ear
    final starPaint = Paint()
      ..color = isDark ? const Color(0xFFF3CA52) : const Color(0xFFF5B923);
    const starC = Offset(w * 0.16, h * 0.24);
    final star = Path()
      ..moveTo(starC.dx, starC.dy - 5)
      ..quadraticBezierTo(starC.dx, starC.dy, starC.dx + 5, starC.dy)
      ..quadraticBezierTo(starC.dx, starC.dy, starC.dx, starC.dy + 5)
      ..quadraticBezierTo(starC.dx, starC.dy, starC.dx - 5, starC.dy)
      ..quadraticBezierTo(starC.dx, starC.dy, starC.dx, starC.dy - 5)
      ..close();
    canvas.drawPath(star, starPaint);

    // Cheerful little gold accent lines above right ear
    canvas.drawLine(
      const Offset(w * 0.80, h * 0.24),
      const Offset(w * 0.87, h * 0.16),
      sparkColor,
    );
    canvas.drawLine(
      const Offset(w * 0.84, h * 0.34),
      const Offset(w * 0.92, h * 0.32),
      sparkColor,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(_InboxBoxFrontPainter oldDelegate) =>
      oldDelegate.isDark != isDark;
}

class _InboxPaperPlanePainter extends CustomPainter {
  const _InboxPaperPlanePainter({required this.isDark});
  final bool isDark;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final cloudPaint = Paint()
      ..color = isDark
          ? const Color(0xFF2D2440).withValues(alpha: 0.7)
          : const Color(0xFFEAE0FA).withValues(alpha: 0.9);
    canvas.drawCircle(Offset(w * 0.18, h + 6), 34, cloudPaint);
    canvas.drawCircle(Offset(w * 0.42, h + 14), 30, cloudPaint);
    canvas.drawCircle(Offset(w * 0.78, h + 10), 38, cloudPaint);

    // Dashed curved trail
    final dashPaint = Paint()
      ..color = isDark ? const Color(0xFF8C73C7) : const Color(0xFFB39CE8)
      ..strokeWidth = 1.6
      ..strokeCap = StrokeCap.round
      ..style = PaintingStyle.stroke;
    final trail = Path()
      ..moveTo(w * 0.34, h * 0.70)
      ..quadraticBezierTo(w * 0.48, h * 0.92, w * 0.60, h * 0.56);
    for (final metric in trail.computeMetrics()) {
      double d = 0;
      while (d < metric.length) {
        canvas.drawPath(
            metric.extractPath(d, (d + 4).clamp(0, metric.length)), dashPaint);
        d += 9;
      }
    }

    // Lavender paper plane
    final planeLight = Paint()
      ..color = isDark ? const Color(0xFF9F82E8) : const Color(0xFFD0BEF7);
    final planeDark = Paint()
      ..color = isDark ? const Color(0xFF6D48C7) : const Color(0xFFA78AE8);
    final wing = Path()
      ..moveTo(w * 0.62, h * 0.52)
      ..lineTo(w * 0.78, h * 0.24)
      ..lineTo(w * 0.70, h * 0.68)
      ..close();
    canvas.drawPath(wing, planeLight);
    final fold = Path()
      ..moveTo(w * 0.66, h * 0.58)
      ..lineTo(w * 0.78, h * 0.24)
      ..lineTo(w * 0.70, h * 0.68)
      ..close();
    canvas.drawPath(fold, planeDark);
  }

  @override
  bool shouldRepaint(_InboxPaperPlanePainter oldDelegate) =>
      oldDelegate.isDark != isDark;
}
