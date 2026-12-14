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
import '../services/adaptation_api.dart';
import '../services/alarm_service.dart';
import '../services/audio_recorder_service.dart';
import '../services/focus_native_controller.dart';
import '../services/lock_screen_service.dart';
import '../services/session_end_chime.dart';
import '../services/voice_playback_service.dart';
import '../services/voice_service.dart';
import '../services/voice_two_tier_service.dart';
import '../widgets/countdown_timer_widget.dart';
import '../widgets/focus_stage_widgets.dart';
import '../widgets/melbel_artwork.dart';
import '../widgets/melbel_ui.dart';
import 'candidate_review_screen.dart';
import 'focus_review_screens.dart';
import 'main_shell_screen.dart';
import 'task_entry_screen.dart';
import 'task_summary_screen.dart';
import '../widgets/hold_to_end_button.dart';

String _checkInWords(String transcript) => transcript
    .toLowerCase()
    .replaceAll(RegExp(r'[^\p{L}\p{M}\p{N}]+', unicode: true), ' ')
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim();

// Chỉ gợi ý khi trọn câu mô tả tiến độ của chính người nói. Câu hỏi,
// trích dẫn và số phần làm được chưa rõ tổng vẫn cần người dùng chọn lại.
const _speakerPrefix = r'(?:(?:tôi|mình|em|con|anh|chị|tớ|tui) )?';
const _unfinishedPhrase =
    r'(?:vẫn )?chưa (?:có )?(?:làm )?(?:xong|hoàn thành)(?: hết)?';
const _halfPhrase =
    r'(?:(?:đã |mới |chỉ mới )?làm (?:xong |được |xong được )|'
    r'còn (?:lại )?)(?:khoảng )?(?:một |1 )?nửa(?: công việc| việc| bài)?(?: rồi)?';
final _halfCheckIn = RegExp(
  '^$_speakerPrefix(?:$_halfPhrase(?: (?:nên |nhưng )?$_speakerPrefix$_unfinishedPhrase)?'
  '|$_unfinishedPhrase $_speakerPrefix$_halfPhrase)(?: ạ| nha| nhé)?\$',
);
final _notYetCheckIn = RegExp(
  '^$_speakerPrefix$_unfinishedPhrase(?: ạ| nha| nhé| đâu)?\$',
);

// #201: câu kể việc đột xuất trọn vẹn, vd. "Mình có việc đột xuất phải đi,
// chưa làm xong" hay "Có việc gấp nên phải dừng". Đột xuất vốn là chưa xong
// nên phần "chưa xong" phía sau không làm câu thành hai lựa chọn.
const _interruptCause =
    r'(?:(?:có |bị |đang có |gặp |bận )?'
    r'(?:(?:việc |chuyện )?(?:đột xuất|bận đột xuất|bận gấp)|'
    r'(?:việc|chuyện) gấp)(?: rồi)?)';
const _urgentEventCause =
    r'(?:(?:có )?(?:cuộc gọi|điện thoại) (?:khẩn|gấp)|'
    r'(?:nhà|gia đình) có việc(?: gấp| đột xuất)?|'
    r'(?:có )?(?:cuộc )?họp (?:khẩn|gấp|đột xuất))';
const _leaveAction =
    r'(?:(?:nên |và |giờ |bây giờ )?'
    '$_speakerPrefix'
    r'(?:phải |cần )?'
    r'(?:đi|ra ngoài|về|dừng lại|dừng|nghỉ|ngưng)'
    r'(?: (?:gấp|ngay|liền|trước|rồi|đây))*)';
final _interruptedCheckIn = RegExp(
  '^$_speakerPrefix(?:$_interruptCause(?: $_leaveAction)?'
  '|$_urgentEventCause $_leaveAction'
  '|(?:phải |cần )(?:đi|ra ngoài|về)(?: (?:gấp|ngay|liền))+)'
  '(?: (?:nên |và |mà )?$_speakerPrefix$_unfinishedPhrase)?(?: ạ| nha| nhé)?\$',
);

// Nhận dạng trên máy không có checkin_hint. Chỉ điền trước khi cả câu
// diễn tả một nửa khối lượng. Không tự gửi hoặc suy đoán từ số phút.
bool isExplicitHalfProgress(String transcript) => RegExp(
  r'^(?:(?:mình|tôi|em|con|tớ|tui|anh|chị) )?(?:(?:đã|mới|chỉ|vừa) )*'
  r'(?:(?:làm được|làm xong|hoàn thành|xong|còn lại|còn) )?'
  r'(?:một nửa|1 nửa|một phần hai|1/2|(?:50|năm mươi) *(?:%|phần trăm))'
  r'(?: (?:công việc|bài tập|bước này|phần việc|rồi|ạ|nhé|thôi))*[.!]?$',
  caseSensitive: false,
).hasMatch(transcript.trim().replaceAll(RegExp(r'\s+'), ' '));

/// Câu Melbel nói khi chưa hiểu lời check-in (#201).
const checkInVoiceRetryPrompt =
    'Mình chưa rõ. Bạn nói hoàn thành, chưa xong, đột xuất hoặc bỏ qua nhé.';

/// Phán đoán lựa chọn Check-in UF5 từ lời nói tiếng Việt.
String? parseCheckInVoiceOutcome(String transcript) {
  // Một số bộ nhận dạng xuất thẳng “½”, “¾” hoặc dấu chia Unicode.
  if (RegExp(r'[?？/⁄∕／¼-¾⅐-⅞"“”‘’«»]').hasMatch(transcript) ||
      transcript.contains("'")) {
    return null;
  }
  var normalizedRaw = transcript;
  // Chấp nhận "hoàn thành 100%" / "xong 100%", nhưng vẫn chặn % khác (vd "50%").
  final hasPercent = RegExp(r'[%％]').hasMatch(normalizedRaw);
  if (hasPercent) {
    final cleaned100 = normalizedRaw.replaceAll(
      RegExp(r'(?:^|\s)100\s*[%％](?=\s|$|[,.!])'),
      ' ',
    );
    if (cleaned100 == normalizedRaw || RegExp(r'[%％]').hasMatch(cleaned100)) {
      return null;
    }
    normalizedRaw = cleaned100;
  }
  var q = _checkInWords(normalizedRaw);
  if (q.isEmpty) {
    return null;
  }
  final earlyPadded = ' $q ';
  bool hasEarly(String pattern) =>
      RegExp(' (?:$pattern) ').hasMatch(earlyPadded);
  // #201: bỏ qua câu nói về người khác, mốc ngày khác, hoàn thành một phần đầu,
  // hoặc "bỏ qua câu hỏi" trong khi vẫn làm tiếp — phải hỏi lại.
  if (hasEarly(
    'người khác|có người|bạn cùng nhóm|bạn học|bạn làm|bạn thân|'
    'bạn mình|bạn tôi|bạn em|bạn ấy|bạn đó|'
    'anh ấy|chị ấy|cô ấy|chú ấy|cậu ấy|người ta|đồng nghiệp|thành viên khác|nhóm khác|ai đó|'
    'hôm qua|hôm kia|hôm trước|hôm nọ|tuần trước|tháng trước|'
    'sáng qua|chiều qua|tối qua|đêm qua|'
    'ngày mai|sáng mai|trưa mai|chiều mai|tối mai|ngày kia|tuần sau|tháng sau|hôm sau|'
    'vẫn thiếu|trang đầu|chương đầu|câu đầu|mục đầu|đoạn đầu|bài đầu|bước đầu|'
    'bỏ qua (?:câu hỏi|câu này|lời hỏi|lời nhắc|thông báo|chuyện này|chuyện đó|phần hỏi)|'
    'vẫn làm tiếp',
  )) {
    return null;
  }
  if (!hasPercent && _interruptedCheckIn.hasMatch(q)) return 'busy';
  // "Gấp" cũng có thể chỉ mức độ ưu tiên. Không lấy riêng vế "chưa
  // xong" để gửi kết quả khi cả câu chưa rõ có phải dừng hay không.
  if (RegExp(r'(?:^| )gấp(?: |$)').hasMatch(q)) return null;
  if (!hasPercent && (_halfCheckIn.hasMatch(q) || _notYetCheckIn.hasMatch(q))) {
    return 'incomplete';
  }
  if (RegExp(r'(hoàn thành|xong)').hasMatch(q)) {
    q = q
        .replaceAll(RegExp(r'(?:^|\s)đúng giờ(?=\s|$)'), ' ')
        .replaceAll(RegExp(r'(?:^|\s)sớm \d+ phút(?=\s|$)'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
  }
  q = q
      .replaceAll(
          RegExp(r'(?:^|\s)đang có việc đột xuất(?=\s|$)'), ' có việc đột xuất ')
      .replaceAll(RegExp(r'(?:^|\s)đang bận(?=\s|$)'), ' bận rồi ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  final padded = ' $q ';
  bool has(String pattern) => RegExp(' (?:$pattern) ').hasMatch(padded);

  // STT có thể viết phân số bằng chữ và bỏ dấu hỏi ở cuối câu.
  const number =
      r'(?:\d+|một|hai|ba|bốn|tư|năm|sáu|bảy|tám|chín|mười|mươi|trăm)';
  if (has('$number (?:\\S+ ){0,2}'
      '(?:trên|trong|phần) (?:tổng (?:số |cộng )?|số )?$number|'
      'còn (?:lại |đến |tới )?$number')) {
    return null;
  }

  // Không ghi kết quả từ câu hỏi, câu phủ định, câu bỏ lửng hoặc nhiều lựa chọn.
  if (has('không|ko|khum|hông|hong|chẳng|đừng|đâu có|ở đâu|đâu rồi|đâu phải|đâu được|'
          'chớ|chả|khoan|hay|hoặc|nếu|liệu|'
          'nghe nói|coi như|xem như|có vẻ|hình như|dường như|nói thử|'
          'đọc lại|vừa nói|hãy nói|bạn chọn|bạn nói|hãy chọn|'
          'một chút|một số|vài|phần lớn|hầu hết|đa số|'
          'tí nữa|lát nữa|chút nữa|mục tiêu|'
          '(?:phải|cần|mong|để) (?:làm )?(?:hoàn thành|xong|bỏ qua|hoãn)|'
          'sắp|gần|suýt|muốn|có lẽ|chắc là|nhầm|à|hả|hở|nhỉ|ư|chứ|sao|một phần|'
          'phần đầu|phần cuối|nửa|chỉ|chờ đã|đợi đã|phút|giờ|tiếng|'
          'nhưng|sẽ|giả sử|ví dụ|chỉ mới|có thể|định|đang|cần phải|'
          'bao giờ|nào|bao lâu|bao nhiêu|gì|mấy|nút|nhấn|bấm|'
          'còn lâu|còn bài|còn bước|còn phần|còn việc|còn câu|còn mục|'
          'mới xong|mới hoàn thành|một nửa|phần trăm|một ít|thì|'
          'có nên|nên bỏ qua|nên hoãn|chắc|vẫn còn|chỉ xong|nữa mới|chưa chắc|nửa chừng|'
          'xong chưa|hoàn thành chưa|đột xuất chưa|bỏ qua chưa|chưa từng|chưa hề') ||
      q.endsWith(' chưa')) {
    return null;
  }
  const unfinished =
      'chưa (?:(?:làm|thể|kịp) )*(?:xong|hoàn thành)(?: rồi| hết| đâu)?|'
      'chưa làm hết';
  final remaining = padded.replaceAll(RegExp(' (?:$unfinished) '), ' ');
  // “Xong, bỏ qua” có hai kết quả, dù riêng chữ “xong” nằm giữa
  // câu không đủ để khẳng định hoàn thành. Hỏi lại thay vì tự bỏ phiên.
  if (remaining.contains(' xong ') &&
      has('bỏ qua|hoãn|đột xuất|bận|$unfinished|dang dở|còn thiếu')) {
    return null;
  }
  final standaloneXong = RegExp(
    r'^(?:(?:tôi|mình|em|con|anh|chị)\s+)?(?:đã\s+)?xong(?:\s+(?:rồi|hết|ạ|nha|nhé|luôn|ngay))*$',
  ).hasMatch(q);
  final choices = {
    if (has('$unfinished|dang dở|còn thiếu|chưa kịp')) 'incomplete',
    if (has('đột xuất|việc bận|bận rồi|bận việc|bận quá|bận mất rồi|'
        '(?:mình|tôi|em|anh|chị) bận'))
      'busy',
    if (has('bỏ qua|hoãn')) 'skipped',
    if (!remaining.contains(' chưa ') &&
        (standaloneXong ||
            RegExp(' (?:hoàn thành|xong rồi|đã xong|xong hết) ')
                .hasMatch(remaining)))
      'completed',
  };
  if (remaining.contains(' chưa ') && !has('chưa kịp')) return null;
  return choices.length == 1 ? choices.single : null;
}

/// Chuyển lỗi kỹ thuật từ Backend lúc bắt đầu phiên sang câu tự nhiên, dễ hiểu (A6).
@visibleForTesting
String humanizeFocusRunError(String raw, {String? code}) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return 'Chưa thể bắt đầu phiên ngay lúc này.';
  final lower = trimmed.toLowerCase();
  if (lower.contains('bước trước') || lower.contains('chưa hoàn thành')) {
    return 'Bước trước vẫn đang chờ xử lý. Bạn có thể mở đề xuất xếp lại lịch hoặc hoàn tất bước trước rồi thử lại.';
  }
  if (lower.contains('khoảng cách') ||
      lower.contains('chồng lấn') ||
      lower.contains('trùng') ||
      lower.contains('15 phút')) {
    return 'Giờ phiên này đang sát hoặc trùng với một phiên khác. Hãy xem lại lịch hoặc đổi giờ cho phù hợp nhé.';
  }
  if (lower.contains('quá sớm') ||
      lower.contains('chưa tới giờ') ||
      lower.contains('chưa đến giờ') ||
      lower.contains('sớm hơn')) {
    return 'Chưa tới khung giờ bắt đầu của phiên này. Bạn có thể đợi gần giờ hơn hoặc xếp lại giờ sớm hơn.';
  }
  if (code == 'START_REQUIRES_REPLAN') {
    return 'Phiên này đang lệch giờ hoặc vướng phiên khác. Mở đề xuất xếp lại lịch để cập nhật nhanh nhé.';
  }
  return trimmed;
}

String _replanReasonForError(String? raw) {
  final lower = (raw ?? '').toLowerCase();
  if (lower.contains('quá sớm') ||
      lower.contains('chưa tới giờ') ||
      lower.contains('chưa đến giờ') ||
      lower.contains('sớm hơn')) {
    return 'early_start';
  }
  return 'missed_start';
}

/// UF3–UF4 flow for an already scheduled Session. The session comes from the
/// confirmed plan; this screen does not create or complete Tasks/Steps.
class FocusScreen extends StatefulWidget {
  const FocusScreen({
    super.key,
    this.adaptationApi,
    this.checkInRecorder,
    this.checkInStt,
    this.checkInSpeech,
  });

  final Uf1VoiceRecorderService? checkInRecorder;
  final TwoTierSttService? checkInStt;
  final OnDeviceSpeechService? checkInSpeech;

  /// Tùy chọn cho test tiêm fake [AdaptationApi] (luồng Đột xuất UF5 → UF6).
  final AdaptationApi? adaptationApi;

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
  bool _pinningRequested = false;
  bool _isPinned = false;
  bool _lockScreenVisible = false;
  bool? _canUseFullScreenIntent;
  bool _awaitingStepCompletionConfirm = false;
  String? _spokenCheckInRunId;
  String? _chimeRunId;
  Future<bool>? _pendingChime;
  bool _speakingCheckIn = false;
  bool _busySpeechHandedOff = false;
  Uf1VoiceRecorderService? _checkInRecorder;
  OnDeviceSpeechService? _checkInSpeech;
  TwoTierSttService? _checkInStt;
  int _checkInTurn = 0;
  int _checkInSpeakTurn = 0;
  Future<void>? _checkInCleanup;
  (String?, String)? _checkInVoiceOwner;
  bool _checkInStarting = false;
  bool _checkInListening = false;
  bool _checkInTranscribing = false;
  bool _checkInOnDeviceOnly = false;
  String? _checkInVoiceHint;
  int? _seenThoughtSavedSignal;
  late final _routeCover = MelbelRouteCoverSubscription(_pauseVoiceForOverlay);

  ({String title, IconData icon}) _runErrorBannerMeta(FocusProvider focus) {
    return switch (focus.runErrorCode) {
      'START_REQUIRES_REPLAN' => (
          title: 'Chưa thể bắt đầu ngay',
          icon: Icons.schedule_rounded,
        ),
      'ACTIVE_RUN_EXISTS' => (
          title: 'Đang có phiên khác hoạt động',
          icon: Icons.play_circle_outline_rounded,
        ),
      'DEVICE_CONFLICT' => (
          title: 'Phiên đang chạy trên thiết bị khác',
          icon: Icons.devices_outlined,
        ),
      'OFFLINE_START_NOT_SUPPORTED' => (
          title: 'Chưa có kết nối mạng',
          icon: Icons.cloud_off_outlined,
        ),
      'REVISION_CONFLICT' => (
          title: 'Lịch vừa có thay đổi',
          icon: Icons.sync_problem_rounded,
        ),
      'OFFLINE_SYNC_PENDING' => (
          title: 'Lưu ý đồng bộ',
          icon: Icons.cloud_off_outlined,
        ),
      _ => (
          title: 'Không thể thực hiện',
          icon: Icons.error_outline_rounded,
        ),
    };
  }

  @override
  void initState() {
    super.initState();
    FocusScreen._openCount++;
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _showOnLockScreenIfRunning(context.read<FocusProvider>());
        unawaited(_refreshFullScreenIntentStatus());
        context.read<FocusProvider>().reportAppVisibility(foreground: true);
      }
    });
  }

  Future<void> _refreshFullScreenIntentStatus() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    final allowed = await LockScreenService.instance.canUseFullScreenIntent();
    if (mounted && allowed != _canUseFullScreenIntent) {
      setState(() => _canUseFullScreenIntent = allowed);
    }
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
    } else if (focus.isMicroTaskRunning) {
      expiresAt = now
          .add(Duration(seconds: focus.microTaskRemainingSeconds))
          .add(FocusNativeController.checkInDndTimeout);
    } else if (focus.awaitingCheckIn || focus.hasOpenCheckIn) {
      expiresAt = now.add(FocusNativeController.checkInDndTimeout);
    }
    if (expiresAt == null) return;
    _lockScreenVisible = true;
    unawaited(
        LockScreenService.instance.setVisible(true, expiresAt: expiresAt));
  }

  void _syncLockScreenVisibility(FocusProvider focus) {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    final shouldKeepOnLockScreen = focus.isActiveRun ||
        focus.isMicroTaskRunning ||
        focus.awaitingCheckIn ||
        focus.hasOpenCheckIn;
    if (shouldKeepOnLockScreen && !_lockScreenVisible) {
      _showOnLockScreenIfRunning(focus);
    } else if (!shouldKeepOnLockScreen &&
        _lockScreenVisible &&
        focus.stage != FocusStage.ended) {
      _lockScreenVisible = false;
      unawaited(LockScreenService.instance.setVisible(false));
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _routeCover.bind(ModalRoute.of(context));
    final focus = context.read<FocusProvider>();
    _observedFocus = focus;
    if (_checkInVoiceOwner != null &&
        (_checkInVoiceOwner != (focus.serverRunId, focus.session?.sessionId) ||
            focus.stage != FocusStage.ended ||
            !focus.canAnswerCheckIn ||
            focus.hasPendingCheckInResponse)) {
      _cancelCheckInVoice();
    }
  }

  void _pauseVoiceForOverlay() {
    _cancelCheckInVoice();
    _stopCheckInPlayback();
  }

  void _stopCheckInPlayback() {
    _checkInSpeakTurn++;
    if (_speakingCheckIn && mounted) {
      setState(() => _speakingCheckIn = false);
    }
    final focus = _observedFocus;
    if (focus?.hasVoicePlayback == true) {
      unawaited(focus!.stopVoicePlayback().catchError((_) {}));
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      final focus = context.read<FocusProvider>();
      focus.refreshDndPermission();
      focus.handleAppResume();
      focus.reportAppVisibility(foreground: true);
      _showOnLockScreenIfRunning(focus);
      unawaited(_refreshFullScreenIntentStatus());
      if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
        unawaited(
            AlarmService.instance.cancelFocusReturnNudge().catchError((_) {}));
        if (focus.stage == FocusStage.ended) {
          unawaited(AlarmService.instance.cancelEnd().catchError((_) {}));
        }
        unawaited(LockScreenService.instance.isFocusPinningActive().then((active) {
          if (mounted && _isPinned != active) {
            setState(() => _isPinned = active);
          }
        }));
      }
      if (focus.stage == FocusStage.ended) {
        focus.refreshRunCheckIn();
        unawaited(focus.checkCheckInExpiry());
        if (focus.serverRunId != null &&
            _chimeRunId == focus.serverRunId &&
            _spokenCheckInRunId != focus.serverRunId &&
            mounted) {
          setState(() {});
        }
      }
    } else if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      _pauseVoiceForOverlay();
    } else if (state == AppLifecycleState.paused) {
      _pauseVoiceForOverlay();
      final focus = context.read<FocusProvider>();
      focus.reportAppVisibility(foreground: false);
      if (focus.isRecording) {
        unawaited(focus.stopAndSaveThought());
      } else if (focus.isStartingRecording) {
        focus.cancelPendingStartRecording();
      }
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

  bool _isLockedWorkStage(FocusProvider focus) =>
      focus.isActiveRun && focus.stage != FocusStage.breakTime;

  void _syncFocusPinning(FocusProvider focus, bool shouldPin) {
    if (shouldPin == _pinningRequested) return;
    _pinningRequested = shouldPin;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      if (shouldPin) {
        final expiresAt = DateTime.now()
            .add(Duration(seconds: focus.remainingSeconds))
            .add(FocusNativeController.checkInDndTimeout);
        await LockScreenService.instance.startFocusPinning(expiresAt: expiresAt);
        final active = await LockScreenService.instance.isFocusPinningActive();
        if (mounted) setState(() => _isPinned = active);
      } else {
        await LockScreenService.instance.stopFocusPinning();
        if (mounted && _isPinned) setState(() => _isPinned = false);
      }
    });
  }

  @override
  void dispose() {
    FocusScreen._openCount--;
    // Rời màn Focus → các màn khác của app không được hiện trên màn khóa.
    if (FocusScreen._openCount == 0 &&
        !kIsWeb &&
        defaultTargetPlatform == TargetPlatform.android) {
      unawaited(LockScreenService.instance.setVisible(false));
      if (_observedFocus?.isActiveRun != true) {
        unawaited(LockScreenService.instance.stopFocusPinning());
      }
    }
    _routeCover.dispose();
    WidgetsBinding.instance.removeObserver(this);
    ++_checkInTurn;
    _checkInSpeakTurn++;
    _checkInStt?.cancel();
    unawaited(
        _checkInRecorder?.dispose().catchError((_) {}) ?? Future<void>.value());
    _checkInSpeech?.dispose();
    if (!_busySpeechHandedOff && _observedFocus?.hasVoicePlayback == true) {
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
    final speakTurn = ++_checkInSpeakTurn;
    setState(() => _speakingCheckIn = true);
    try {
      await focus.voicePlayback.speakCheckInPrompt(
        fallbackText: 'Phiên xong rồi. Bạn làm đến đâu rồi?',
        kind: 'final',
        isFinalSessionOfStep: session?.isLastSessionOfStep ?? false,
        expectedOutput: session?.expectedOutput,
      );
    } catch (_) {
      // Giữ UI check-in ngay cả khi phát audio lỗi.
    } finally {
      if (mounted && speakTurn == _checkInSpeakTurn) {
        setState(() => _speakingCheckIn = false);
      }
    }
  }

  Future<void> _replayOrStopPrompt(
    FocusProvider focus,
    FocusSessionInfo? session,
  ) async {
    if (_pendingChime != null) {
      _checkInSpeakTurn++;
      await SessionEndChime.instance.stop();
      if (!mounted || !focus.canAnswerCheckIn || _checkInStarting) return;
    }
    if (_speakingCheckIn ||
        (focus.hasVoicePlayback && focus.voicePlayback.isSpeaking)) {
      _checkInSpeakTurn++;
      await focus.stopVoicePlayback();
      if (mounted) setState(() => _speakingCheckIn = false);
      return;
    }
    await _speakCheckInPrompt(focus, session);
  }

  void _cancelCheckInVoice() {
    ++_checkInTurn;
    _stopCheckInPlayback();
    _checkInVoiceOwner = null;
    _checkInStt?.cancel();
    if (_checkInListening || _checkInStarting) {
      _checkInCleanup ??=
          _cancelCheckInCapture().whenComplete(() => _checkInCleanup = null);
    }
    if (_checkInListening || _checkInTranscribing || _checkInStarting) {
      setState(() {
        _checkInListening = false;
        _checkInTranscribing = false;
        _checkInStarting = false;
      });
    }
  }

  Future<void> _cancelCheckInCapture() async {
    await _checkInRecorder?.cancel().catchError((_) {});
    await _checkInSpeech?.cancel().catchError((_) {});
  }

  Future<void> _toggleCheckInVoice(
    FocusProvider focus,
    FocusSessionInfo session,
  ) async {
    if (_checkInTranscribing ||
        _checkInStarting ||
        focus.runCommandBusy ||
        _checkInRecorder?.isFinalizing == true) {
      return;
    }
    final stopping = _checkInListening;
    final turn = stopping ? _checkInTurn : ++_checkInTurn;
    final runId = focus.serverRunId;
    _checkInVoiceOwner = (runId, session.sessionId);
    setState(() => _checkInStarting = true);
    bool current() =>
        mounted &&
        turn == _checkInTurn &&
        focus.serverRunId == runId &&
        focus.session?.sessionId == session.sessionId &&
        focus.stage == FocusStage.ended &&
        focus.canAnswerCheckIn &&
        !focus.hasPendingCheckInResponse;
    try {
      if (!stopping) {
        await _checkInCleanup;
        if (!current()) return;
        if (_pendingChime != null) {
          await SessionEndChime.instance.stop();
          if (!current()) return;
        }
        await focus.stopVoicePlayback();
      }
      if (!mounted || !current() || ModalRoute.isCurrentOf(context) == false) {
        return;
      }
      await _listenForCheckIn(focus, session, current);
    } finally {
      if (mounted && turn == _checkInTurn) {
        setState(() => _checkInStarting = false);
      }
    }
  }

  Future<void> _listenForCheckIn(
    FocusProvider focus,
    FocusSessionInfo session,
    bool Function() current,
  ) async {
    if (mounted && _speakingCheckIn) {
      setState(() => _speakingCheckIn = false);
    }

    final useNativeRecorder = !kIsWeb &&
        widget.checkInSpeech == null &&
        defaultTargetPlatform == TargetPlatform.android &&
        !_checkInOnDeviceOnly;

    if (useNativeRecorder) {
      final recorder = _checkInRecorder ??=
          widget.checkInRecorder ?? Uf1VoiceRecorderService();
      // Khi tự dừng, chỉ callback của lượt thu đó được nhận và xóa tệp.
      if (recorder.isFinalizing || (_checkInListening && !recorder.isRecording)) {
        return;
      }
      recorder.onAutoStopped = (rec) {
        if (current() && _checkInListening) {
          unawaited(_transcribeCheckInRecording(focus, session, rec, current));
        } else {
          unawaited(recorder.deleteRecording(rec.path));
        }
      };
      recorder.onAutoStopFailed = (error) {
        if (!current()) return;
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
          if (current()) {
            unawaited(
              _transcribeCheckInRecording(focus, session, recording, current),
            );
          } else {
            await recorder.deleteRecording(recording.path);
          }
        } on RecorderException catch (error) {
          if (current()) {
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
          if (current()) {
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
        if (!current()) await recorder.cancel();
      } on RecorderException catch (error) {
        if (current()) {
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
        if (current()) {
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

    final speech =
        _checkInSpeech ??= widget.checkInSpeech ?? OnDeviceSpeechService();
    // "Hoàn thành" có thể chỉ là phần đầu của "Hoàn thành chưa?".
    // Chỉ kết quả cuối mới được đổi trạng thái phiên, kể cả khi chạm Dừng.
    void retry([String? hint]) {
      if (!current() || !_checkInListening) return;
      setState(() {
        _checkInListening = false;
        _checkInVoiceHint =
            hint ?? 'Chưa nghe rõ. Bạn nói lại hoặc chọn thẻ nhé.';
      });
    }

    if (_checkInListening) {
      try {
        await speech.finishListening();
      } catch (_) {
        await speech.cancel().catchError((_) {});
      } finally {
        retry();
      }
      return;
    }
    setState(() {
      _checkInListening = true;
      _checkInVoiceHint = null;
    });
    const unavailable = 'Chưa bật được mic. Bạn chạm trực tiếp thẻ bên dưới nhé.';
    try {
      final started = await speech.start(
        onWords: (words, isFinal) {
          if (!current() || !_checkInListening || !isFinal) return;
          final cleaned = words.trim();
          if (cleaned.isEmpty) return retry();
          setState(() => _checkInListening = false);
          unawaited(_handleCheckInTranscript(focus, session, cleaned));
        },
        onError: (_) => retry(),
        onDone: retry,
      );
      if (!started) retry(unavailable);
    } catch (_) {
      retry(unavailable);
    }
  }


  Future<void> _transcribeCheckInRecording(
    FocusProvider focus,
    FocusSessionInfo session,
    ThoughtRecording recording,
    bool Function() current,
  ) async {
    final recorder = _checkInRecorder;
    final stt = _checkInStt ??= widget.checkInStt ??
        TwoTierSttService.fromVoiceService(VoiceTranscriptionService.forCheckIn());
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
      if (!current()) return;
      if (result.lowConfidence) {
        setState(() => _checkInVoiceHint =
            'Chưa nghe rõ. Bạn nói lại hoặc chọn thẻ nhé.');
        _askToRepeatCheckIn(focus);
        return;
      }
      await _handleCheckInTranscript(focus, session, result.text, halfHint: result.halfComplete);
    } on SttCancelled {
      if (current()) setState(() => _checkInVoiceHint = null);
    } on SttNeedsOnDeviceFallback catch (e) {
      if (current()) {
        setState(() {
          _checkInOnDeviceOnly = true;
          _checkInVoiceHint = e.userMessage;
        });
      }
    } on ApiException catch (e) {
      if (current()) setState(() => _checkInVoiceHint = e.message);
    } catch (_) {
      if (current()) {
        setState(() => _checkInVoiceHint =
            'Chưa chuyển được lời nói. Bạn thử lại hoặc chọn thẻ nhé.');
      }
    } finally {
      if (recorder != null) {
        await recorder.deleteRecording(recording.path);
      }
      if (current()) setState(() => _checkInTranscribing = false);
    }
  }

  void _askToRepeatCheckIn(FocusProvider focus) {
    if (!mounted ||
        ModalRoute.isCurrentOf(context) == false ||
        !focus.canAnswerCheckIn ||
        focus.hasPendingCheckInResponse) {
      return;
    }
    unawaited(focus.voicePlayback
        .speakText(checkInVoiceRetryPrompt)
        .then((_) {}, onError: (_) {}));
  }

  Future<void> _handleCheckInTranscript(
    FocusProvider focus,
    FocusSessionInfo session,
    String transcript, {
    bool halfHint = false,
  }) async {
    if (ModalRoute.isCurrentOf(context) == false || focus.runCommandBusy) return;
    final half = halfHint || isExplicitHalfProgress(transcript);
    final outcome = half ? 'incomplete' : parseCheckInVoiceOutcome(transcript);
    if (outcome == null) {
      setState(() {
        _checkInVoiceHint =
            'Nghe được: "$transcript". Hãy nói "Hoàn thành", "Chưa xong", "Việc đột xuất" hoặc "Bỏ qua", hoặc chạm thẻ bên dưới.';
      });
      // #201: voice-first nên Melbel hỏi lại thành tiếng, không chỉ hiện chữ.
      _askToRepeatCheckIn(focus);
      return;
    }
    setState(() => _checkInVoiceHint = null);
    if (outcome == 'skipped') {
      await _chooseSkip(focus);
    } else {
      await _reviewOutcome(
        focus,
        session,
        outcome,
        halfRemaining: half || (outcome == 'incomplete' &&
            _halfCheckIn.hasMatch(_checkInWords(transcript))),
      );
    }
  }

  /// #87: cất suy nghĩ xong vẫn ở lại màn tập trung; chỉ hiện SnackBar nhẹ
  /// kèm Hoàn tác 5 giây (Project.md §7.2). Lần build đầu chỉ ghi nhận mốc để
  /// không hiện lại SnackBar cũ khi mở lại màn hình.
  void _maybeShowThoughtSavedSnackBar(FocusProvider focus) {
    final signal = focus.thoughtSavedSignal;
    final seen = _seenThoughtSavedSignal;
    _seenThoughtSavedSignal = signal;
    if (seen == null || signal == seen) return;
    // Câu ngắn để không bị cắt chữ cạnh nút Hoàn tác.
    final isAudio = focus.thoughts.isNotEmpty &&
        focus.thoughts.first.inputType == 'audio';
    final message = isAudio ? 'Đã lưu ghi âm' : 'Đã lưu ghi chú';
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      showMelbelUndoSnackBar(
        context,
        message: message,
        onUndo: () => unawaited(focus.undoLastThought()),
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final focus = context.watch<FocusProvider>();
    _maybeShowThoughtSavedSnackBar(focus);
    _syncLockScreenVisibility(focus);
    if (focus.consumeMicroTaskElapsedReady() &&
        !focus.isActiveRun &&
        !focus.runCommandBusy &&
        !focus.startRequiresReplan &&
        ModalRoute.of(context)?.isCurrent != false) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final current = context.read<FocusProvider>();
        if (current.stage == FocusStage.ready &&
            !current.isActiveRun &&
            !current.runCommandBusy &&
            !current.startRequiresReplan) {
          unawaited(current.startRun());
        }
      });
    }
    final session = focus.session;
    final runId = focus.serverRunId;
    final life = WidgetsBinding.instance.lifecycleState;
    if (focus.stage == FocusStage.ended &&
        runId != null &&
        _chimeRunId != runId &&
        ModalRoute.isCurrentOf(context) != false &&
        SessionEndChime.shouldRing(
          naturalEndAt: focus.naturalEndAt,
          now: focus.runClockNow,
        )) {
      _chimeRunId = runId;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted ||
            ModalRoute.isCurrentOf(this.context) == false ||
            focus.serverRunId != runId ||
            focus.stage != FocusStage.ended) {
          return;
        }
        if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
          _lockScreenVisible = true;
          unawaited(
            LockScreenService.instance
                .setVisible(
                  true,
                  turnScreenOn: true,
                  expiresAt:
                      DateTime.now().add(FocusNativeController.checkInDndTimeout),
                )
                .catchError((_) => false),
          );
          unawaited(AlarmService.instance.cancelEnd().catchError((_) {}));
        }
        unawaited(HapticFeedback.heavyImpact().catchError((_) {}));
        // Chuông theo giờ kết thúc cục bộ, độc lập với độ trễ của /end.
        final chime = SessionEndChime.instance.ring(runId: runId);
        _pendingChime = chime;
        unawaited(chime.then((_) {
          if (identical(_pendingChime, chime)) _pendingChime = null;
        }));
      });
    }
    if (focus.stage == FocusStage.ended &&
        runId != null &&
        runId != _spokenCheckInRunId &&
        ModalRoute.isCurrentOf(context) != false &&
        (life == null || life == AppLifecycleState.resumed)) {
      final turn = _checkInTurn;
      final speech = _checkInSpeakTurn;
      bool stillCurrent() {
        final state = WidgetsBinding.instance.lifecycleState;
        return mounted &&
            (state == null || state == AppLifecycleState.resumed) &&
            turn == _checkInTurn &&
            speech == _checkInSpeakTurn &&
            ModalRoute.isCurrentOf(this.context) != false &&
            focus.serverRunId == runId &&
            focus.stage == FocusStage.ended &&
            !_checkInListening &&
            !_checkInStarting &&
            !_checkInTranscribing;
      }

      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (!stillCurrent() || _spokenCheckInRunId == runId) return;
        if (!focus.hasOpenCheckIn || !focus.canAnswerCheckIn) return;
        _spokenCheckInRunId = runId;
        if (_chimeRunId == runId) await _pendingChime;
        if (!mounted || !stillCurrent()) return;
        final currentFocus = this.context.read<FocusProvider>();
        if (currentFocus == focus && currentFocus.canAnswerCheckIn) {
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
    final lockedWork = _isLockedWorkStage(focus);
    if (focus.stage != FocusStage.ended) {
      _awaitingStepCompletionConfirm = false;
    }
    _syncFocusPinning(focus, lockedWork);

    return PopScope(
      canPop: !lockedWork,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && lockedWork && MelbelTapDebounce.allow()) {
          showMelbelSnackBar(
            context,
            'Phiên đang chạy. Giữ nút "Kết thúc phiên" 2 giây nếu bạn cần dừng sớm.',
          );
        }
      },
      child: MelbelPageBackdrop(
      showTopCloud: false,
      showBottomClouds: false,
      warmCanvas: true,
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
                                child: Builder(
                                  builder: (context) {
                                    final meta = _runErrorBannerMeta(focus);
                                    return FocusInfoCard(
                                      icon: meta.icon,
                                      title: meta.title,
                                      subtitle: humanizeFocusRunError(
                                        focus.runError!,
                                        code: focus.runErrorCode,
                                      ),
                                      tone: MelbelCardTone.amber,
                                    );
                                  },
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
              : Stack(
                  children: [
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: 0,
                      height: 64,
                      child: IgnorePointer(
                        child: RepaintBoundary(
                          child: CustomPaint(
                            painter: MelbelBottomWavePainter(
                              isDark:
                                  Theme.of(context).brightness == Brightness.dark,
                              showCornerTicks: true,
                            ),
                          ),
                        ),
                      ),
                    ),
                    ListView(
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
                        child: Builder(
                          builder: (context) {
                            final meta = _runErrorBannerMeta(focus);
                            return FocusInfoCard(
                              icon: meta.icon,
                              title: meta.title,
                              subtitle: humanizeFocusRunError(
                                focus.runError!,
                                code: focus.runErrorCode,
                              ),
                              tone: MelbelCardTone.amber,
                            );
                          },
                        ),
                      ),
                    if (focus.startRequiresReplan) ...[
                      Padding(
                        padding: const EdgeInsets.only(bottom: 10),
                        child: PrimaryCta(
                          label: 'Mở đề xuất xếp lại lịch',
                          icon: Icons.event_repeat_rounded,
                          onPressed: () async {
                            await Navigator.of(context).push(
                              MaterialPageRoute<void>(
                                builder: (_) => ScheduleChangeReasonScreen(
                                  session: session,
                                  initialReason:
                                      _replanReasonForError(focus.runError),
                                ),
                              ),
                            );
                            if (!context.mounted) return;
                            context.read<FocusProvider>().clearRunError();
                          },
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.only(bottom: 10),
                        child: SecondaryCta(
                          label: 'Xem lịch',
                          icon: Icons.calendar_month_outlined,
                          onPressed: () => Navigator.of(context)
                              .pushReplacementNamed('/calendar'),
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Center(
                          child: TextButton.icon(
                            onPressed: focus.runCommandBusy
                                ? null
                                : () {
                                    focus.clearRunError();
                                    unawaited(focus.startLateRun());
                                  },
                            icon: const Icon(Icons.play_arrow_rounded, size: 18),
                            label: const Text('Bắt đầu luôn'),
                          ),
                        ),
                      ),
                    ],
                    if (focus.hasBlockingActiveRun) ...[
                      Padding(
                        padding: const EdgeInsets.only(bottom: 10),
                        child: PrimaryCta(
                          label: 'Mở phiên đang chạy',
                          icon: Icons.play_arrow_rounded,
                          onPressed: focus.runCommandBusy
                              ? null
                              : () => focus.adoptBlockingActiveRun(),
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.only(bottom: 12),
                        child: SecondaryCta(
                          label: 'Kết thúc phiên cũ',
                          icon: Icons.stop_circle_outlined,
                          onPressed: focus.runCommandBusy
                              ? null
                              : () => focus.endBlockingActiveRun(),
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
                  ],
                ),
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
        return 'Tập trung chuyên sâu';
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
      case FocusStage.thoughtSaved:
        return _active(context, focus, session);
      case FocusStage.breakTime:
        return _break(context, focus, session);
      case FocusStage.recovery:
        return _recovery(context, focus, session);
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

  void _tryWarmup(FocusProvider focus, {bool startTimer = false}) {
    if (!focus.canStartMicroTask) {
      showMelbelSnackBar(
        context,
        focus.startRequiresReplan
            ? 'Hãy xem đề xuất xếp lại lịch trước khi khởi động.'
            : 'Bạn có thể khởi động từ 15 phút trước giờ hẹn.',
      );
      return;
    }
    if (startTimer) {
      focus.continueFromMicroTask();
    } else {
      focus.showMicroTask();
    }
  }

  Widget _reminder(
    BuildContext context,
    FocusProvider focus,
    FocusSessionInfo session,
  ) {
    final palette = context.melbel;
    final text = Theme.of(context).textTheme;
    final reminderAt =
        session.scheduledStart.subtract(FocusProvider.warmupLeadTime);

    return MelbelEntrance(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 4, 4, 8),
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
                        tone: MelbelCardTone.sage,
                      ),
                      const SizedBox(height: 8),
                      Text(
                        'Sắp đến lúc bắt đầu',
                        style: text.headlineSmall?.copyWith(
                          fontSize: 21,
                          fontWeight: FontWeight.w800,
                          color: MelbelCalmSurface.ink(
                            Theme.of(context).brightness == Brightness.dark,
                          ),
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
                      interactive: false,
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
          if (session.microTaskText.trim().isNotEmpty) ...[
            Tooltip(
              message: 'Xem việc khởi động 2 phút',
              child: PrimaryCta(
                label: 'Khởi động 2 phút',
                icon: Icons.spa_outlined,
                onPressed:
                    focus.runCommandBusy ? null : () => _tryWarmup(focus),
              ),
            ),
            const SizedBox(height: 10),
            if (!focus.startRequiresReplan)
              SecondaryCta(
                label: 'Bắt đầu phiên chính',
                icon: Icons.play_arrow_rounded,
                onPressed: focus.runCommandBusy ? null : focus.startRun,
              ),
          ] else if (!focus.startRequiresReplan) ...[
            PrimaryCta(
              label: 'Bắt đầu phiên chính',
              icon: Icons.play_arrow_rounded,
              onPressed: focus.runCommandBusy ? null : focus.startRun,
            ),
            const SizedBox(height: 10),
            SecondaryCta(
              label: 'Xem lịch',
              icon: Icons.calendar_month_outlined,
              onPressed: () => Navigator.of(context).pop(),
            ),
          ],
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
                color: const Color(0xFF2B2139),
                borderRadius: BorderRadius.circular(24),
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
                            interactive: false,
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
            elevated: false,
            flatSpecShadow: false,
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
            elevated: false,
            flatSpecShadow: false,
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
                          icon: Icons.timer_outlined,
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
                          interactive: false,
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
              color: MelbelCalmSurface.warmCard(
                Theme.of(context).brightness == Brightness.dark,
              ),
              elevated: false,
              flatSpecShadow: false,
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
            onPressed: focus.isMicroTaskRunning || focus.runCommandBusy
                ? null
                : () => _tryWarmup(focus, startTimer: true),
          ),
          const SizedBox(height: 8),
          SecondaryCta(
            label: 'Bắt đầu phiên chính',
            onPressed: focus.runCommandBusy ? null : () {
              focus.skipMicroTask();
              unawaited(focus.startRun());
            },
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
          if (!kIsWeb &&
              defaultTargetPlatform == TargetPlatform.android &&
              _canUseFullScreenIntent == false) ...[
            if (focus.supportsDnd) const SizedBox(height: 8),
            const FocusInfoCard(
              icon: Icons.screen_lock_portrait_rounded,
              title: 'Chưa bật hiện trên màn hình khóa',
              subtitle:
                  'Bật "Thông báo toàn màn hình" để hết phiên tự sáng màn Check-in.',
              tone: MelbelCardTone.muted,
            ),
          ],
          const SizedBox(height: 20),
          if (!focus.startRequiresReplan) ...[
            PrimaryCta(
              label:
                  'Bắt đầu đếm giờ ${focusMinutes(session.plannedDurationSeconds)} phút',
              icon: Icons.play_arrow_rounded,
              onPressed: focus.runCommandBusy ? null : focus.startRun,
            ),
            const SizedBox(height: 10),
          ],
          SecondaryCta(
            label: 'Khởi động 2 phút',
            icon: Icons.spa_outlined,
            onPressed: focus.runCommandBusy ? null : () => _tryWarmup(focus),
          ),
          if (session.taskId != null && session.taskId!.isNotEmpty) ...[
            const SizedBox(height: 6),
            Center(
              child: TextButton.icon(
                onPressed: focus.runCommandBusy
                    ? null
                    : () async {
                        final changed = await showMelbelSessionManageSheet(
                          context,
                          session: session,
                        );
                        if (changed && context.mounted) {
                          Navigator.of(context).pop();
                        }
                      },
                icon: const Icon(Icons.edit_calendar_outlined, size: 18),
                label: const Text('Đổi giờ / Đổi lịch'),
              ),
            ),
          ],
          if (focus.supportsDnd && !focus.dndPermission) ...[
            const SizedBox(height: 6),
            Center(
              child: TextButton(
                onPressed: focus.openDndSettings,
                child: const Text('Cấp quyền Không làm phiền'),
              ),
            ),
          ],
          if (!kIsWeb &&
              defaultTargetPlatform == TargetPlatform.android &&
              _canUseFullScreenIntent == false) ...[
            const SizedBox(height: 4),
            Center(
              child: TextButton(
                onPressed: () async {
                  await AlarmService.instance
                      .requestFullScreenIntentPermission();
                  unawaited(_refreshFullScreenIntentStatus());
                },
                child: const Text('Bật hiện trên màn hình khóa'),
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
          if (!focus.startRequiresReplan) ...[
            PrimaryCta(
              label: 'Bắt đầu phiên ngay',
              icon: Icons.play_arrow_rounded,
              onPressed: focus.runCommandBusy ? null : focus.startLateRun,
            ),
            const SizedBox(height: 6),
          ],
          Center(
            child: TextButton(
              onPressed: () => focus.startSession(session),
              child: const Text('Quay lại chuẩn bị'),
            ),
          ),
          if (session.taskId != null && session.taskId!.isNotEmpty)
            Center(
              child: TextButton.icon(
                onPressed: focus.runCommandBusy
                    ? null
                    : () async {
                        final changed = await showMelbelSessionManageSheet(
                          context,
                          session: session,
                        );
                        if (changed && context.mounted) {
                          Navigator.of(context).pop();
                        }
                      },
                icon: const Icon(Icons.edit_calendar_outlined, size: 18),
                label: const Text('Đổi giờ / Đổi lịch'),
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
                  '${formatFocusClock(session.scheduledStart)} · ${focusMinutes(session.plannedDurationSeconds)}p',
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
          interactive: false,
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

    // Đang tập trung (1-Step UI, issue #65): bỏ cả thanh thao tác — không lối
    // về Trang chủ, không mở danh sách suy nghĩ (UF4 cấm đọc suy nghĩ trong
    // phiên). Chỉ còn nút Kết thúc phải giữ 2 giây; nút Cất suy nghĩ vẫn ở giữa màn.
    if (!isBreak) {
      return SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
          child: HoldToEndButton(onConfirmed: () => _endEarly(context, focus)),
        ),
      );
    }

    void goHome() {
      _pinningRequested = false;
      _isPinned = false;
      unawaited(LockScreenService.instance.stopFocusPinning());
      if (MainShellScreen.hasActiveShell) {
        MainShellScreen.returnHome(context);
      } else {
        Navigator.of(context).maybePop();
      }
    }

    Widget actionTile({
      required IconData icon,
      required String tooltip,
      required VoidCallback onPressed,
      Color? tint,
      Color? fill,
      int badgeCount = 0,
    }) {
      final fg = tint ?? palette.onSurfaceVariant;
      return Expanded(
        child: Semantics(
          label: tooltip,
          button: true,
          child: Tooltip(
            message: tooltip,
            child: Material(
              color: fill ?? Colors.transparent,
              borderRadius: BorderRadius.circular(18),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                borderRadius: BorderRadius.circular(18),
                onTap: onPressed,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 48),
                  child: Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(icon, size: 22, color: fg),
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
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              DecoratedBox(
                decoration: BoxDecoration(
                  color:
                      palette.surface.withValues(alpha: isDark ? 0.78 : 0.88),
                  borderRadius: BorderRadius.circular(22),
                  border: highContrast
                      ? Border.all(
                          color: palette.controlOutline,
                          width: 1.5,
                        )
                      : null,
                ),
                child: Padding(
                  padding: const EdgeInsets.all(3),
                  child: Row(
                    children: [
                      actionTile(
                        icon: Icons.home_outlined,
                        tooltip: 'Về trang chủ',
                        onPressed: goHome,
                      ),
                      const SizedBox(width: 4),
                      actionTile(
                        icon: Icons.inbox_outlined,
                        tooltip: isBreak ? 'Kho lưu trữ' : 'Mở Kho lưu trữ',
                        tint: palette.onSageSoft,
                        fill: palette.sageSoft.withValues(alpha: 0.7),
                        badgeCount: focus.thoughts.length,
                        onPressed: () => _showThoughts(context, focus),
                      ),
                    ],
                  ),
                ),
              ),
            ],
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
    final screenW = MediaQuery.sizeOf(context).width;
    final ringSize = (screenW - 88).clamp(184.0, 224.0);
    final endAnchor = focus.remainingSeconds > 0
        ? formatFocusClock(
            DateTime.now().add(Duration(seconds: focus.remainingSeconds)),
          )
        : null;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          session.stepTitle,
          textAlign: TextAlign.center,
          style: text.titleSmall?.copyWith(
            fontSize: 15,
            color: palette.onSurfaceVariant,
            fontWeight: FontWeight.w600,
          ),
        ),
        if (focus.segments.length > 1) ...[
          const SizedBox(height: 6),
          Text(
            'Chặng ${focus.segmentIndex + 1}/${focus.segments.length}',
            textAlign: TextAlign.center,
            style: text.labelLarge?.copyWith(
              color: palette.onSurfaceVariant,
              fontWeight: FontWeight.w700,
            ),
          ),
        ],
        const SizedBox(height: 10),
        MelbelFocusTimerRing(
          timeText: formatFocusTimer(focus.remainingSeconds),
          progress: 1 - progress,
          subtitle: 'Đang tập trung',
          isBreak: false,
          isOffline: focus.isOffline,
          showWaveBackdrop: true,
          size: ringSize,
        ),
        if (endAnchor != null) ...[
          const SizedBox(height: 8),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.schedule_outlined,
                size: 17,
                color: palette.onSurface,
              ),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  'Hết giờ lúc $endAnchor',
                  overflow: TextOverflow.ellipsis,
                  style: text.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                    color: palette.onSurface,
                  ),
                ),
              ),
            ],
          ),
        ],
        if (focus.segments.length > 1) ...[
          const SizedBox(height: 12),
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
        if (focus.dndApplied || _isPinned) ...[
          const SizedBox(height: 10),
          Center(
            child: MelbelStatusPill(
              icon: Icons.shield_outlined,
              label: focus.dndApplied && _isPinned
                  ? 'Đã bật DND & Ghim màn'
                  : _isPinned
                      ? 'Đã ghim màn hình'
                      : 'Đã bật DND',
              tone: MelbelCardTone.sage,
            ),
          ),
        ],
        if (focus.alarmScheduled == false) ...[
          const SizedBox(height: 10),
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
              Flexible(
                child: Text(
                  'Chưa bật chuông',
                  overflow: TextOverflow.ellipsis,
                  style: text.labelSmall?.copyWith(
                    fontSize: 13,
                    color: palette.amberInk,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        ],
        const SizedBox(height: 22),
        FocusHoldToRecord(
          key: _recordButtonKey,
          isRecording: focus.isRecording,
          minimal: true,
          onStart: focus.beginRecording,
          onStop: focus.stopAndSaveThought,
          onCancel: focus.cancelRecording,
        ),
        if (!focus.isRecording &&
            focus.lastError != null &&
            focus.lastError!.trim().isNotEmpty) ...[
          const SizedBox(height: 6),
          Text(
            focus.lastError!,
            key: const ValueKey('focus-record-hint-error'),
            textAlign: TextAlign.center,
            style: text.bodySmall?.copyWith(
              color: palette.amberInk,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
        const SizedBox(height: 10),
        Center(
          child: Tooltip(
            message: 'Nhập bằng bàn phím',
            child: OutlinedButton.icon(
              key: const ValueKey('focus-quick-type-thought'),
              style: OutlinedButton.styleFrom(
                minimumSize: const Size(48, 48),
                shape: const StadiumBorder(),
              ),
              onPressed: focus.isRecording
                  ? null
                  : () => _openQuickTypeThoughtSheet(context, focus),
              icon: const Icon(Icons.keyboard_alt_outlined, size: 20),
              label: const Text('Nhập bằng bàn phím'),
            ),
          ),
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
    final screenW = MediaQuery.sizeOf(context).width;
    final ringSize = (screenW - 88).clamp(184.0, 224.0);
    final endAnchor = focus.remainingSeconds > 0
        ? formatFocusClock(
            DateTime.now().add(Duration(seconds: focus.remainingSeconds)),
          )
        : null;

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
        MelbelFocusTimerRing(
          timeText: formatFocusTimer(focus.remainingSeconds),
          progress: 1 - progress,
          subtitle: 'Đang nghỉ',
          isBreak: true,
          showWaveBackdrop: true,
          size: ringSize,
        ),
        if (endAnchor != null) ...[
          const SizedBox(height: 10),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.schedule_outlined,
                size: 17,
                color: palette.onSurface,
              ),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  'Quay lại lúc $endAnchor',
                  overflow: TextOverflow.ellipsis,
                  style: text.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                    color: palette.onSurface,
                  ),
                ),
              ),
            ],
          ),
        ],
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
          // Không mở Hộp suy nghĩ trong phiên (UF4: không đọc/sửa suy nghĩ
          // khi phiên còn chạy) — xem lại sau khi kết thúc phiên.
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
            label: 'Bấm để thử ghi lại',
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
            subtitle:
                'Chưa nghe được. Bạn nhập bằng bàn phím nhé — nội dung vẫn được lưu.',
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
            if (showVoiceDock && !_awaitingStepCompletionConfirm) ...[
              Tooltip(
                message: _checkInListening
                    ? 'Dừng nghe'
                    : _checkInTranscribing
                        ? 'Đang chuyển lời…'
                        : _checkInOnDeviceOnly
                            ? 'Nói trên máy để trả lời'
                            : 'Trả lời bằng giọng nói',
                child: PrimaryCta(
                  key: const ValueKey('checkin-primary-mic'),
                  height: 58,
                  icon: _checkInListening
                      ? Icons.stop_rounded
                      : Icons.mic_rounded,
                  label: _checkInListening
                      ? 'Dừng'
                      : _checkInTranscribing
                          ? 'Đang chuyển lời…'
                          : _checkInStarting
                              ? 'Đang mở mic…'
                              : 'Nói',
                  onPressed: focus.runCommandBusy ||
                          _checkInTranscribing ||
                          _checkInStarting
                      ? null
                      : () => _toggleCheckInVoice(focus, session),
                ),
              ),
              const SizedBox(height: 8),
            ],
            if (_checkInTranscribing ||
                (showVoiceDock && !_awaitingStepCompletionConfirm) ||
                focus.serverRunId != null)
              Row(
                children: [
                  if (showVoiceDock &&
                      !_awaitingStepCompletionConfirm &&
                      _checkInTranscribing)
                    _FocusToolbarPill(
                      icon: Icons.close_rounded,
                      label: 'Hủy',
                      tooltip: 'Hủy chuyển lời',
                      tone: MelbelCardTone.muted,
                      onPressed: _cancelCheckInVoice,
                    )
                  else if (showVoiceDock && !_awaitingStepCompletionConfirm)
                    Expanded(
                      child: Text(
                        'Hoặc chọn nhanh',
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                              color: palette.onSurfaceVariant,
                              fontWeight: FontWeight.w600,
                            ),
                      ),
                    )
                  else
                    const Spacer(),
                  if ((showVoiceDock && !_awaitingStepCompletionConfirm) ||
                      focus.serverRunId != null)
                    PopupMenuButton<String>(
                      key: const ValueKey('checkin-more-menu'),
                      tooltip: 'Tùy chọn khác',
                      icon: Icon(
                        Icons.more_horiz_rounded,
                        color: palette.onSurfaceVariant,
                      ),
                      onSelected: (value) {
                        if (value == 'replay') {
                          unawaited(_replayOrStopPrompt(focus, session));
                        } else if (value == 'edit_duration') {
                          unawaited(_openActualCorrectionSheet(focus));
                        }
                      },
                      itemBuilder: (context) => [
                        if (showVoiceDock && !_awaitingStepCompletionConfirm)
                          PopupMenuItem<String>(
                            value: 'replay',
                            enabled: !(focus.runCommandBusy ||
                                _checkInListening ||
                                _checkInTranscribing ||
                                _checkInStarting),
                            child: Row(
                              children: [
                                Icon(
                                  isSpeaking
                                      ? Icons.volume_off_rounded
                                      : Icons.volume_up_rounded,
                                  size: 18,
                                ),
                                const SizedBox(width: 10),
                                Text(isSpeaking ? 'Dừng đọc' : 'Nghe lại'),
                              ],
                            ),
                          ),
                        if (focus.serverRunId != null)
                          PopupMenuItem<String>(
                            value: 'edit_duration',
                            enabled: !focus.runCommandBusy,
                            child: const Tooltip(
                              message: 'Sửa thời gian thực tế',
                              child: Row(
                                children: [
                                  Icon(Icons.edit_outlined, size: 18),
                                  SizedBox(width: 10),
                                  Text('Sửa giờ'),
                                ],
                              ),
                            ),
                          ),
                      ],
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
          if (showVoiceDock &&
              _awaitingStepCompletionConfirm &&
              session.isLastSessionOfStep) ...[
            MelbelCard(
              key: const ValueKey('focus-inline-step-completion'),
              tone: MelbelCardTone.sage,
              elevated: false,
              flatSpecShadow: false,
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    "Xong luôn bước '${session.stepTitle}' chưa?",
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                          color: palette.onSurface,
                          fontWeight: FontWeight.w800,
                        ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'Ghi nhận riêng kết quả của bước.',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: palette.onSurfaceVariant,
                        ),
                  ),
                  const SizedBox(height: 12),
                  PrimaryCta(
                    label: 'Đã xong bước',
                    onPressed: focus.runCommandBusy
                        ? null
                        : () => _submitCompletedOutcome(
                              focus,
                              session,
                              stepCompleted: true,
                            ),
                  ),
                  const SizedBox(height: 8),
                  SecondaryCta(
                    label: 'Bước chưa xong',
                    onPressed: focus.runCommandBusy
                        ? null
                        : () => _submitCompletedOutcome(
                              focus,
                              session,
                              stepCompleted: false,
                            ),
                  ),
                ],
              ),
            ),
          ] else if (showVoiceDock) ...[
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
          if (!focus.canAnswerCheckIn &&
              focus.serverRunId != null && !focus.skippedWholeStep) ...[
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
          if (focus.thoughts.isNotEmpty) ...[
            const SizedBox(height: 10),
            Center(
              child: Tooltip(
                message: 'Mở Kho lưu trữ',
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
                      const Text('Kho lưu trữ'),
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
            ),
          ],
        ],
      ),
    );
  }

  Future<void> _chooseSkip(FocusProvider focus) async {
    _cancelCheckInVoice();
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
    String outcome, {
    bool halfRemaining = false,
  }) async {
    _cancelCheckInVoice();
    await focus.stopVoicePlayback();
    if (!mounted || focus.session?.sessionId != session.sessionId) return;
    if (outcome == 'completed') {
      if (session.isLastSessionOfStep) {
        setState(() => _awaitingStepCompletionConfirm = true);
        return;
      }
      await _submitCompletedOutcome(focus, session, stepCompleted: null);
      return;
    }
    if (outcome == 'busy') {
      final messenger = ScaffoldMessenger.maybeOf(context);
      final navigator =
          Navigator.of(context, rootNavigator: MainShellScreen.hasActiveShell);
      final runId = focus.serverRunId;
      await focus.answerCheckIn('busy');
      if (!mounted) return;
      if (focus.runError != null) {
        showMelbelSnackBar(context, focus.runError!);
        return;
      }
      if (focus.canAnswerCheckIn) return;
      final effectiveRunId = focus.serverRunId ?? runId;
      final adaptation = widget.adaptationApi ?? AdaptationApi(ApiClient());
      final proposalFuture = _createBusyProposal(
        adaptation,
        runId: effectiveRunId,
        taskId: session.taskId,
        onProposalCached: focus.markScheduleSynced,
      );
      Map<String, dynamic>? proposal;
      try {
        proposal = await proposalFuture.timeout(const Duration(seconds: 3));
      } on TimeoutException {
        unawaited(proposalFuture);
      }
      final makeupClock = proposal == null ? null : _busyMakeupClock(proposal);
      final isPending = proposal?['status'] == 'pending';
      final hasChanges = proposal != null && _busyProposalHasChanges(proposal);
      final message = makeupClock != null
          ? 'Mình đã xếp phần còn lại lúc $makeupClock.'
          : (isPending && hasChanges)
              ? 'Mình đã chuẩn bị lịch bù cho phần còn lại.'
              : (proposal != null && isPending)
                  ? 'Đã ghi bận đột xuất. Giữ nguyên lịch hiện tại.'
                  : 'Đã ghi bận đột xuất. Bạn có thể xem lịch bù sau.';
      if (!mounted || ModalRoute.isCurrentOf(context) == false) return;
      // Lời xác nhận đi cùng SnackBar ở Home. Màn check-in được hủy
      // sau hiệu ứng chuyển trang, không được cắt ngang câu này.
      _busySpeechHandedOff = focus.hasVoicePlayback;
      if (MainShellScreen.hasActiveShell) {
        MainShellScreen.returnHome(context, tabIndex: 0);
      } else {
        Navigator.of(context).maybePop();
      }
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (messenger == null || !messenger.mounted) return;
        final life = WidgetsBinding.instance.lifecycleState;
        if (_busySpeechHandedOff &&
            (life == null || life == AppLifecycleState.resumed) &&
            !VoicePlaybackService.isAnyRecording &&
            !VoicePlaybackService.isAnySpeaking) {
          unawaited(focus.voicePlayback
              .speakText(message)
              .then<void>((_) {}, onError: (_) {}));
        }
        messenger
          ..clearSnackBars()
          ..showSnackBar(
            SnackBar(
              content: Text(message),
              duration: const Duration(seconds: 6),
              behavior: SnackBarBehavior.floating,
              action: SnackBarAction(
                label: 'Xem lịch bù',
                onPressed: () {
                  navigator.push(
                    MaterialPageRoute<void>(
                      builder: (_) => ScheduleComparisonScreen(
                        reason: 'Việc đột xuất',
                        session: session,
                        runId: effectiveRunId,
                        taskId: session.taskId,
                        trigger: 'checkin_busy',
                        proposalId: proposal?['proposal_id'] as String?,
                        api: adaptation,
                      ),
                    ),
                  );
                },
              ),
            ),
          );
      });
      return;
    }
    String? note;
    if (outcome == 'incomplete') {
      final runId = focus.serverRunId;
      note = await Navigator.of(context).push<String>(
        MaterialPageRoute(
          builder: (_) => UnfinishedReviewScreen(
            session: session,
            halfRemaining: halfRemaining,
          ),
        ),
      );
      if (!mounted ||
          note == null ||
          focus.session?.sessionId != session.sessionId ||
          runId != focus.serverRunId ||
          !focus.canAnswerCheckIn) {
        return;
      }
    }
    // Chỉ ghi nhận phần đã làm sau khi bấm xác nhận và còn chọn một nửa.
    final confirmedHalf = halfRemaining &&
        (note == 'Còn khoảng nửa' || (note?.startsWith('Còn khoảng nửa · ') ?? false));
    if (confirmedHalf) {
      note = note!.replaceFirst('Còn khoảng nửa', 'Còn 50% công việc.');
    }
    await focus.answerCheckIn(confirmedHalf ? 'partial' : outcome, remainingNote: note);
    if (!mounted) return;
    if (focus.runError != null) {
      showMelbelSnackBar(context, focus.runError!);
      return;
    }
    if (focus.canAnswerCheckIn) return;
    await Navigator.of(context).pushReplacement<void, void>(
      MaterialPageRoute<void>(
        builder: (_) => ScheduleChangeReasonScreen(
          session: session,
          runId: focus.serverRunId,
          initialReason: 'checkin_incomplete',
        ),
      ),
    );
  }

  Future<void> _submitCompletedOutcome(
    FocusProvider focus,
    FocusSessionInfo session, {
    required bool? stepCompleted,
  }) async {
    if (_awaitingStepCompletionConfirm && mounted) {
      _cancelCheckInVoice();
      setState(() => _awaitingStepCompletionConfirm = false);
    } else {
      _awaitingStepCompletionConfirm = false;
    }
    await focus.answerCheckIn('completed', stepCompleted: stepCompleted);
    if (!mounted) return;
    if (focus.runError != null) {
      showMelbelSnackBar(context, focus.runError!);
      return;
    }
    if (focus.canAnswerCheckIn) return;
    await Navigator.of(context).pushReplacement<void, void>(
      MaterialPageRoute<void>(
        builder: (_) => NextFocusActionScreen(session: session),
      ),
    );
  }

  String? _busyMakeupClock(Map<String, dynamic> proposal) {
    final changes = proposal['proposed_changes'];
    if (changes is! Map) return null;
    for (final key in const ['sessions_to_add', 'sessions_to_move']) {
      final list = changes[key];
      if (list is! List) continue;
      for (final item in list.whereType<Map>()) {
        final rawStart = (item['after'] as Map?)?['start'] ??
            item['to_start'] ??
            item['scheduled_start'];
        if (rawStart is! String) continue;
        final parsed = DateTime.tryParse(rawStart)?.toLocal();
        if (parsed != null) {
          return '${parsed.hour.toString().padLeft(2, '0')}:'
              '${parsed.minute.toString().padLeft(2, '0')}';
        }
      }
    }
    return null;
  }

  bool _busyProposalHasChanges(Map<String, dynamic> proposal) {
    final changes = proposal['proposed_changes'];
    if (changes is! Map) return false;
    for (final key in const [
      'sessions_to_add',
      'sessions_to_move',
      'sessions_to_cancel',
      'steps_to_skip',
    ]) {
      final list = changes[key];
      if (list is List && list.isNotEmpty) return true;
    }
    return false;
  }

  Future<Map<String, dynamic>?> _createBusyProposal(
    AdaptationApi adaptation, {
    required String? runId,
    required String? taskId,
    VoidCallback? onProposalCached,
  }) async {
    try {
      Map<String, dynamic>? proposal;
      if (runId != null && runId.isNotEmpty) {
        try {
          proposal = await adaptation.createProposal(runId, 'checkin_busy');
        } catch (_) {
          proposal = null;
        }
      }
      if ((proposal == null || proposal['status'] != 'pending') &&
          taskId != null &&
          taskId.isNotEmpty) {
        proposal = await adaptation.createProposalForTask(
          taskId: taskId,
          reason: 'checkin_busy',
        );
      }
      if (proposal != null && proposal['status'] == 'pending') {
        await adaptation.cacheProposal(proposal);
        onProposalCached?.call();
      }
      return proposal;
    } catch (_) {
      // Người dùng đang có việc gấp → không chặn thoát ra vì lỗi mạng khi tạo đề xuất.
      return null;
    }
  }

  Future<void> _leave(BuildContext context, FocusProvider focus) async {
    Navigator.of(context).pop();
  }

  /// Gọi sau khi người dùng đã giữ nút Kết thúc đủ 2 giây ([HoldToEndButton]).
  Future<void> _endEarly(BuildContext context, FocusProvider focus) async {
    _pinningRequested = false;
    _isPinned = false;
    unawaited(LockScreenService.instance.stopFocusPinning());
    await focus.endEarly();
  }

  Future<void> _openQuickTypeThoughtSheet(
    BuildContext context,
    FocusProvider focus,
  ) async {
    final savedText = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (_) => const _QuickTypeThoughtSheet(),
    );
    if (savedText == null || savedText.isEmpty || !context.mounted) return;
    // Trong phiên: cùng đường lưu với ghi âm để có Hoàn tác 5 giây (#87).
    await focus.saveTextThought(savedText);
  }

  Future<void> _showThoughts(BuildContext context, FocusProvider focus) {
    _pauseVoiceForOverlay();
    return Navigator.of(context).push<void>(
      MaterialPageRoute(builder: (_) => const ThoughtInboxScreen()),
    );
  }

  Future<void> _openActualCorrectionSheet(FocusProvider focus) async {
    _pauseVoiceForOverlay();
    final initialMinutes = (focus.actualWorkSeconds / 60).round();
    final result = await showModalBottomSheet<({int minutes, String reason})>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (_) => _ActualTimeCorrectionSheet(
        initialMinutes: initialMinutes,
        currentActualSeconds: focus.actualWorkSeconds,
      ),
    );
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
      showMelbelSnackBar(context, 'Đã cập nhật thời gian làm thực tế.');
    }
  }
}

class ThoughtInboxScreen extends StatefulWidget {
  const ThoughtInboxScreen({super.key});

  @override
  State<ThoughtInboxScreen> createState() => _ThoughtInboxScreenState();
}

class _ThoughtInboxScreenState extends State<ThoughtInboxScreen>
    with WidgetsBindingObserver {
  final _audioPlayer = AudioPlayer();
  final TextEditingController _quickThoughtController = TextEditingController();
  String? _playingThoughtId;
  bool _showDraft = false;
  bool _isConverting = false;
  List<PlanningDraftModel> _serverDrafts = const [];
  bool _loadingDrafts = false;
  Timer? _autoSyncTimer;
  StreamSubscription<void>? _audioCompleteSub;
  static const String _inboxWhisper = 'Cất ý tưởng';
  FocusProvider? _focusForRecording;
  late final _routeCover = MelbelRouteCoverSubscription(_pauseInboxOverlay);

  /// Khoảng thử đồng bộ lại khi Hộp đang mở mà còn ghi chú chữ chưa lên
  /// server (#91): có mạng lại là nhãn tự chuyển "Đã đồng bộ", không cần chạm.
  static const Duration autoSyncInterval = Duration(seconds: 10);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _audioCompleteSub = _audioPlayer.onPlayerComplete.listen((_) {
      if (mounted && _playingThoughtId != null) {
        setState(() => _playingThoughtId = null);
      }
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_syncAndLoadThoughts());
    });
    _autoSyncTimer = Timer.periodic(autoSyncInterval, (_) {
      if (!mounted) return;
      final hasPendingText = context
          .read<FocusProvider>()
          .thoughts
          .any((t) => !t.isAudio && !t.isSyncedToAccount);
      if (hasPendingText) unawaited(_syncAndLoadThoughts());
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _routeCover.bind(ModalRoute.of(context));
    final focus = context.read<FocusProvider>();
    if (!identical(focus, _focusForRecording)) {
      _detachRecordingCallbacks();
      _focusForRecording = focus;
      focus.onInboxRecordingSaved = _onInboxRecordingSaved;
      focus.onInboxRecordingFailed = _onInboxRecordingFailed;
    }
  }

  void _detachRecordingCallbacks() {
    final focus = _focusForRecording;
    if (focus == null) return;
    if (focus.onInboxRecordingSaved == _onInboxRecordingSaved) {
      focus.onInboxRecordingSaved = null;
    }
    if (focus.onInboxRecordingFailed == _onInboxRecordingFailed) {
      focus.onInboxRecordingFailed = null;
    }
  }

  /// #92: lưu ghi âm xong chỉ thêm 1 mục mới, không tự STT/LLM hay tạo việc.
  void _onInboxRecordingSaved(ThoughtRecord thought) {
    if (!mounted) return;
    final focus = context.read<FocusProvider>();
    showMelbelUndoSnackBar(
      context,
      message: 'Đã lưu ghi âm',
      onUndo: () => unawaited(focus.undoLastThought()),
    );
  }

  void _onInboxRecordingFailed(String message) {
    if (!mounted) return;
    showMelbelSnackBar(context, message);
  }

  Future<void> _toggleInboxRecording(FocusProvider focus) async {
    if (focus.isInboxRecording) {
      await focus.stopAndSaveInboxRecording();
    } else {
      FocusScope.of(context).unfocus();
      await _audioPlayer.stop();
      if (mounted) setState(() => _playingThoughtId = null);
      await focus.beginInboxRecording();
    }
  }

  String _formatRecordingElapsed(Duration elapsed) {
    final m = elapsed.inMinutes;
    final s = (elapsed.inSeconds % 60).toString().padLeft(2, '0');
    return '$m:$s';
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
          draft.clarificationIssues.isNotEmpty ||
          task.deadline != null ||
          task.scope.trim().isNotEmpty ||
          task.hasAvailability) {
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
        showMelbelSnackBar(
          context,
          'Bản nháp này đã được chốt thành công việc.',
        );
        return;
      }
      showMelbelSnackBar(context, '$error');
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
      showMelbelSnackBar(context, 'Đã xóa bản nháp công việc.');
    } catch (error) {
      if (!mounted) return;
      if (error is ApiException && error.isConfirmedDraftTransition) {
        unawaited(_loadServerDrafts());
        showMelbelSnackBar(
          context,
          'Bản nháp này đã được chốt thành công việc.',
        );
        return;
      }
      showMelbelSnackBar(context, '$error');
    }
  }

  String _draftDisplayTitle(PlanningDraftModel draft, TaskProvider task) {
    if (task.draft?.draftId == draft.draftId && task.title.trim().isNotEmpty) {
      return TaskProvider.conciseDraftTitle(
        task.title,
        task.inputText,
      );
    }
    final concise = TaskProvider.conciseDraftTitle(
      draft.title,
      draft.rawInput ?? '',
    );
    return concise.isNotEmpty ? concise : 'Bản nháp chưa đặt tên';
  }

  String _draftStageLabel(PlanningDraftModel draft) {
    if (draft.candidateRef != null) return 'Đã có phương án';
    if (draft.stage == 'collecting') return 'Đang nhập thông tin';
    return 'Chờ xem lại & lên lịch';
  }

  /// Hàng thay cho ô gõ khi đang thu / đang lưu ghi âm trong Hộp suy nghĩ.
  Widget _buildInboxRecordingRow(BuildContext context, FocusProvider focus) {
    final palette = context.melbel;
    final theme = Theme.of(context);
    final state = focus.inboxRecordingState;
    final saving = state == InboxRecordingState.saving ||
        state == InboxRecordingState.cancelling;
    final starting = state == InboxRecordingState.starting;
    final label = switch (state) {
      InboxRecordingState.saving => 'Đang lưu ghi âm…',
      InboxRecordingState.cancelling => 'Đang hủy…',
      InboxRecordingState.starting => 'Đang mở micro…',
      _ =>
        'Đang ghi âm ${_formatRecordingElapsed(focus.inboxRecordingElapsed)}',
    };
    return Row(
      key: const ValueKey('thought-inbox-recording-row'),
      children: [
        if (saving || starting)
          const SizedBox(
            width: 14,
            height: 14,
            child: CircularProgressIndicator(strokeWidth: 2),
          )
        else
          Container(
            width: 12,
            height: 12,
            decoration: const BoxDecoration(
              color: Color(0xFFD64545),
              shape: BoxShape.circle,
            ),
          ),
        const SizedBox(width: 10),
        Expanded(
          child: Semantics(
            liveRegion: true,
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodyMedium?.copyWith(
                fontSize: 15,
                fontWeight: FontWeight.w600,
                color: palette.onSurface,
              ),
            ),
          ),
        ),
        // Lúc micro đang mở không hiện nút: lần chạm thứ hai của bấm đúp mic
        // sẽ không rơi trúng Hủy. Rời màn vẫn hủy được (dispose).
        if (!saving && !starting) ...[
          TextButton(
            key: const ValueKey('thought-inbox-record-cancel'),
            onPressed: () => unawaited(focus.cancelInboxRecording()),
            style: TextButton.styleFrom(minimumSize: const Size(48, 44)),
            child: const Text('Hủy'),
          ),
          Tooltip(
            message: 'Dừng và lưu',
            child: IconButton(
              key: const ValueKey('thought-inbox-record-stop'),
              onPressed: () => unawaited(focus.stopAndSaveInboxRecording()),
              icon: const Icon(Icons.stop_circle_rounded),
              color: const Color(0xFFD64545),
              iconSize: 30,
              constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
            ),
          ),
        ],
      ],
    );
  }

  Future<void> _submitQuickThought(FocusProvider focus) async {
    final text = _quickThoughtController.text.trim();
    if (text.isEmpty) return;
    _quickThoughtController.clear();
    await focus.saveQuickThought(text);
  }

  void _pauseInboxOverlay() {
    unawaited(_audioPlayer.stop().catchError((_) {}));
    if (mounted && _playingThoughtId != null) {
      setState(() => _playingThoughtId = null);
    }
    final focus = _focusForRecording;
    if (focus != null) {
      unawaited(focus.cancelInboxRecording().catchError((_) {}));
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.hidden &&
        state != AppLifecycleState.paused &&
        state != AppLifecycleState.detached) {
      return;
    }
    _pauseInboxOverlay();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _routeCover.dispose();
    _autoSyncTimer?.cancel();
    unawaited(_audioCompleteSub?.cancel());
    final focus = _focusForRecording;
    _detachRecordingCallbacks();
    if (focus != null) {
      // Rời màn khi đang thu hoặc micro còn đang khởi động: hủy bản dở, không
      // lưu và không thu ngầm.
      unawaited(focus.cancelInboxRecording());
    }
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

    Widget buildThoughtItem(ThoughtRecord thought) {
      final canConvert = !focus.isActiveRun &&
          !focus.hasUnfinishedServerRun &&
          !focus.awaitingCheckIn &&
          !focus.needsEndSync &&
          !focus.runCommandBusy &&
          !focus.isRecording &&
          !focus.isStartingRecording &&
          focus.inboxRecordingState == InboxRecordingState.idle &&
          !task.hasUnconfirmedDraft &&
          thought.serverThoughtId != null &&
          !_isConverting &&
          !task.isApiBusy;
      return FocusThoughtTile(
          thought: thought,
          isPlaying: _playingThoughtId == thought.id,
          onPlay:
              thought.audioPath == null ? null : () => _playThought(thought),
          onConvert: canConvert ? () => _convertThought(focus, task, thought) : null,
          onTranscribe: canConvert && !kIsWeb && thought.isAudio &&
                  thought.localAudioPath != null && (thought.text ?? '').trim().isEmpty
              ? () => _convertThought(focus, task, thought, sendAudio: true)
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
    }

    final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 2.0;
    final captureCardBg =
        isDark ? const Color(0xFF40334F) : const Color(0xFFF3E9FF);
    final inputFill = isDark ? MelbelCalmSurface.warmCard(true) : Colors.white;
    final addBtnColor = isDark ? palette.sage : const Color(0xFF7040B5);
    final addBtnIconColor = isDark ? palette.onSage : Colors.white;

    return FocusReviewPage(
      title: 'Kho lưu trữ',
      children: [
        Stack(
          clipBehavior: Clip.none,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 22),
              child: Container(
                decoration: BoxDecoration(
                  color: captureCardBg,
                  borderRadius: BorderRadius.circular(20),
                  border: highContrast
                      ? Border.all(
                          color: palette.controlOutline,
                          width: 1.5,
                        )
                      : null,
                ),
                padding: const EdgeInsets.fromLTRB(14, 14, 14, 13),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(right: 96),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _inboxWhisper,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.titleMedium?.copyWith(
                              fontSize: 21,
                              height: 1.2,
                              fontWeight: FontWeight.w700,
                              color: MelbelCalmSurface.ink(isDark),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 12),
                    Container(
                      constraints: const BoxConstraints(minHeight: 48),
                      padding: const EdgeInsets.fromLTRB(15, 4, 5, 4),
                      decoration: BoxDecoration(
                        color: inputFill,
                        borderRadius: BorderRadius.circular(15),
                        border: highContrast
                            ? Border.all(
                                color: palette.controlOutline,
                                width: 1.5,
                              )
                            : null,
                      ),
                      child: focus.inboxRecordingState !=
                              InboxRecordingState.idle
                          ? _buildInboxRecordingRow(context, focus)
                          : Row(
                        children: [
                          Expanded(
                            child: TextField(
                              controller: _quickThoughtController,
                              style: theme.textTheme.bodyMedium?.copyWith(
                                fontSize: 16,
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
                                contentPadding:
                                    const EdgeInsets.symmetric(vertical: 8),
                              ),
                            ),
                          ),
                          const SizedBox(width: 2),
                          Tooltip(
                            message: 'Ghi âm suy nghĩ',
                            child: IconButton(
                              key: const ValueKey('thought-inbox-record'),
                              onPressed: focus.canRecordInInbox
                                  ? () =>
                                      unawaited(_toggleInboxRecording(focus))
                                  : null,
                              icon: const Icon(Icons.mic_none_rounded),
                              color: addBtnColor,
                              iconSize: 24,
                              constraints: const BoxConstraints(
                                minWidth: 44,
                                minHeight: 44,
                              ),
                            ),
                          ),
                          const SizedBox(width: 2),
                          Tooltip(
                            message: 'Cất suy nghĩ',
                            child: Semantics(
                              button: true,
                              label: 'Cất suy nghĩ',
                              excludeSemantics: true,
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onTap: () =>
                                    unawaited(_submitQuickThought(focus)),
                                child: SizedBox(
                                  width: 44,
                                  height: 44,
                                  child: Center(
                                    child: Material(
                                      color: addBtnColor,
                                      borderRadius: BorderRadius.circular(12),
                                      clipBehavior: Clip.antiAlias,
                                      child: InkWell(
                                        borderRadius: BorderRadius.circular(12),
                                        onTap: () => unawaited(
                                            _submitQuickThought(focus)),
                                        child: SizedBox(
                                          width: 40,
                                          height: 40,
                                          child: Center(
                                            child: Icon(
                                              Icons.add_rounded,
                                              color: addBtnIconColor,
                                              size: 22,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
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
              width: 92,
              height: 74,
              child: IgnorePointer(
                child: ExcludeSemantics(
                  child: Image.asset(
                    MelbelAssets.catInBox,
                    fit: BoxFit.contain,
                    filterQuality: FilterQuality.medium,
                    gaplessPlayback: true,
                    cacheWidth: (92 * dpr).round().clamp(160, 720),
                  ),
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
                      showMelbelSnackBar(context, 'Đã xóa bản nháp công việc.');
                    } catch (error) {
                      if (!context.mounted) return;
                      showMelbelSnackBar(context, '$error');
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
            elevated: false,
            flatSpecShadow: false,
            padding: const EdgeInsets.all(12),
            child: const Row(
              children: [
                MelbelArtwork(
                  asset: MelbelAssets.summaryColorSwatches,
                  width: 56,
                  height: 60,
                  interactive: false,
                  semanticLabel: 'Chưa có công việc nháp',
                ),
                SizedBox(width: 12),
                Expanded(child: Text('Chưa có bản nháp.')),
              ],
            ),
          ),
        if (!_showDraft && focus.thoughts.isEmpty)
          MelbelCard(
            borderRadius: MelbelMetrics.cardRadius,
            tone: MelbelCardTone.muted,
            elevated: false,
            flatSpecShadow: false,
            padding: const EdgeInsets.all(12),
            child: const Row(
              children: [
                MelbelArtwork(
                  asset: MelbelAssets.summaryTargetChecklist,
                  width: 60,
                  height: 52,
                  interactive: false,
                  semanticLabel: 'Cất ý tưởng mới',
                ),
                SizedBox(width: 12),
                Expanded(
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
      ],
    );
  }

  Future<void> _convertThought(
    FocusProvider focus,
    TaskProvider task,
    ThoughtRecord thought, {
    bool sendAudio = false,
  }) async {
    if (!mounted || _isConverting || ModalRoute.of(context)?.isCurrent != true) {
      return;
    }
    final text = await Navigator.of(context).push<String>(
      MaterialPageRoute(
        builder: (_) => _ThoughtDraftEntry(
          initialText: thought.text ?? '',
          sendAudio: sendAudio,
          transcribe: kIsWeb || thought.localAudioPath == null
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
        showMelbelSnackBar(
          context,
          'Đã chuyển thành bản nháp. Bạn có thể kiểm tra và phân tích lại sau.',
        );
      }
      if (!mounted) return;
      await Navigator.of(context).push<void>(
        MaterialPageRoute(builder: (_) => const TaskSummaryScreen()),
      );
      if (mounted) unawaited(_loadServerDrafts());
    } catch (error) {
      if (mounted) {
        showMelbelSnackBar(context, error.toString());
      }
    } finally {
      if (mounted) setState(() => _isConverting = false);
    }
  }

  Future<void> _playThought(ThoughtRecord thought) async {
    final path = thought.audioPath;
    if (path == null) return;
    final focus = context.read<FocusProvider>();
    if (focus.inboxRecordingState != InboxRecordingState.idle) {
      showMelbelSnackBar(context, 'Hãy dừng ghi âm trước khi nghe lại.');
      return;
    }
    try {
      if (_playingThoughtId == thought.id) {
        await _audioPlayer.stop();
        setState(() => _playingThoughtId = null);
      } else {
        await VoicePlaybackService.stopAny();
        if (!mounted) return;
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
      }
    } catch (_) {
      if (mounted) {
        setState(() => _playingThoughtId = null);
        showMelbelSnackBar(context, 'Chưa phát được tệp ghi âm này.');
      }
    }
  }
}

@visibleForTesting
Widget debugThoughtDraftEntry({
  required Future<String> Function(TwoTierSttService stt) transcribe,
  OnDeviceSpeechService? speech,
}) =>
    _ThoughtDraftEntry(initialText: '', transcribe: transcribe, speech: speech);

class _ThoughtDraftEntry extends StatefulWidget {
  const _ThoughtDraftEntry({
    required this.initialText,
    this.transcribe,
    this.speech,
    this.sendAudio = false,
  });
  final bool sendAudio;
  final String initialText;
  final Future<String> Function(TwoTierSttService stt)? transcribe;
  final OnDeviceSpeechService? speech;

  @override
  State<_ThoughtDraftEntry> createState() => _ThoughtDraftEntryState();
}

class _ThoughtDraftEntryState extends State<_ThoughtDraftEntry>
    with WidgetsBindingObserver {
  late final _text = TextEditingController(text: widget.initialText);
  final TwoTierSttService _stt =
      TwoTierSttService.fromVoiceService(VoiceTranscriptionService());
  OnDeviceSpeechService? _speech;
  bool _transcribing = false;
  bool _listeningFallback = false;
  bool _startingMic = false;
  bool _showOnDeviceMic = false;
  int _voiceTurn = 0;
  String? _hint;
  String get _melbelWhisper => widget.transcribe == null
      ? 'Biến thành việc nhé!'
      : widget.sendAudio
          ? 'Bạn có thể sửa nội dung trước khi tạo việc.'
          : 'Nhập nội dung bên dưới. Chỉ khi chọn chuyển thành chữ, bạn mới gửi ghi âm cho máy chủ.';
  late final _routeCover = MelbelRouteCoverSubscription(_pauseVoiceForOverlay);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // Only the explicit send action on the audio tile opts into STT.
    if (widget.sendAudio && widget.transcribe != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted ||
            _voiceTurn != 0 ||
            _text.text.trim().isNotEmpty ||
            ModalRoute.isCurrentOf(context) != true ||
            WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
          return;
        }
        unawaited(_transcribe());
      });
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _routeCover.bind(ModalRoute.of(context));
  }

  void _pauseVoiceForOverlay() {
    ++_voiceTurn;
    _stt.cancel();
    unawaited(_speech?.cancel().catchError((_) {}) ?? Future<void>.value());
    if (mounted && (_transcribing || _listeningFallback || _startingMic)) {
      setState(() {
        _transcribing = false;
        _listeningFallback = false;
        _startingMic = false;
      });
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.hidden &&
        state != AppLifecycleState.paused &&
        state != AppLifecycleState.detached) {
      return;
    }
    _pauseVoiceForOverlay();
  }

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
    if (_transcribing || _startingMic || _listeningFallback) return;
    final turn = ++_voiceTurn;
    final original = _text.text;
    bool current() => mounted && turn == _voiceTurn &&
        ModalRoute.isCurrentOf(context) != false;
    setState(() {
      _transcribing = true;
      _hint = null;
    });
    try {
      final text = await widget.transcribe!(_stt);
      if (current() && _text.text == original && text.trim().isNotEmpty) {
        _text.text = text;
      }
    } on SttCancelled {
      if (current()) setState(() => _hint = null);
    } on SttNeedsOnDeviceFallback catch (e) {
      if (current()) {
        setState(() {
          _showOnDeviceMic = true;
          _hint = e.userMessage;
        });
      }
    } catch (_) {
      if (mounted && current()) {
        showMelbelSnackBar(
          context,
          'Chưa chuyển được ghi âm. Bạn có thể nhập chữ.',
        );
      }
    } finally {
      if (current()) setState(() => _transcribing = false);
    }
  }

  Future<void> _toggleOnDeviceMic() async {
    if (_startingMic || _transcribing) return;
    final speech = _speech ??= widget.speech ?? OnDeviceSpeechService();
    if (_listeningFallback) {
      final turn = _voiceTurn;
      setState(() => _startingMic = true);
      try {
        await speech.finishListening();
      } catch (_) {
      } finally {
        if (mounted && turn == _voiceTurn) {
          setState(() {
            ++_voiceTurn;
            _listeningFallback = false;
            _startingMic = false;
          });
        }
      }
      return;
    }
    final turn = ++_voiceTurn;
    bool current() => mounted && turn == _voiceTurn &&
        ModalRoute.isCurrentOf(context) != false;
    var lastText = _text.text;
    void done([String? hint]) {
      if (!current()) return;
      // Không nhận callback muộn, kể cả khi start() trả về sau kết quả cuối.
      setState(() {
        ++_voiceTurn;
        _startingMic = false;
        _listeningFallback = false;
        _hint = hint;
      });
    }
    const unavailable = 'Chưa bật được mic trên máy. Bạn có thể nhập chữ bên dưới.';
    setState(() {
      _startingMic = true;
      _listeningFallback = false;
      _hint = null;
    });
    try {
      await VoicePlaybackService.stopAny();
      if (!current()) return;
      final started = await speech.start(
        onWords: (words, isFinal) {
          if (!current()) return;
          if (words.trim().isNotEmpty && _text.text == lastText) {
            _text.text = lastText = words;
          }
          if (isFinal) done();
        },
        onError: (_) => done('Chưa nhận được giọng nói. Bạn có thể nhập chữ bên dưới.'),
        onDone: done,
      );
      if (!current()) return;
      if (started) {
        setState(() => _listeningFallback = true);
      } else {
        done(unavailable);
      }
    } catch (_) {
      done(unavailable);
    } finally {
      if (current()) setState(() => _startingMic = false);
    }
  }

  @override
  void dispose() {
    ++_voiceTurn;
    WidgetsBinding.instance.removeObserver(this);
    _routeCover.dispose();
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
                onPressed: _transcribing || _startingMic || _listeningFallback
                    ? null
                    : _transcribe,
              ),
              if (_transcribing)
                TextButton(
                  onPressed: _pauseVoiceForOverlay,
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
            onPressed: _transcribing || _startingMic ? null : _toggleOnDeviceMic,
          ),
        if (_startingMic && !_listeningFallback)
          Text(
            'Đang mở micro…',
            style: textTheme.bodySmall?.copyWith(
              color: palette.onSurfaceVariant,
            ),
          ),
        if (_hint != null)
          Text(
            _hint!,
            style: textTheme.bodySmall?.copyWith(
              color: palette.onSurfaceVariant,
            ),
          ),
        MelbelCard(
          elevated: false,
          flatSpecShadow: false,
          color: MelbelCalmSurface.warmCard(isDark),
          borderRadius: MelbelMetrics.cardRadius,
          padding: EdgeInsets.zero,
          child: Stack(
            children: [
              Positioned(
                left: 0,
                top: 0,
                bottom: 0,
                width: 4.5,
                child: ColoredBox(color: palette.sage),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16.5, 12, 12, 12),
                child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            MelbelStickerBadge(
                              icon: Icons.inbox_outlined,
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
                              interactive: false,
                              semanticLabel: 'Ý tưởng công việc',
                            ),
                          ],
                        ),
                        const SizedBox(height: 10),
                        TextField(
                          enabled: !_listeningFallback && !_startingMic,
                          controller: _text,
                          minLines: 2,
                          maxLines: 5,
                          onChanged: (_) {
                            // Editing takes ownership even if the user clears
                            // the field again before the response arrives.
                            if (_transcribing) {
                              _pauseVoiceForOverlay();
                            } else {
                              setState(() {});
                            }
                          },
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
                                visualDensity: VisualDensity.compact,
                                label: Text(chip.$1),
                                backgroundColor: palette.sageSoft,
                                side: MediaQuery.highContrastOf(context)
                                    ? BorderSide(
                                        color: palette.controlOutline,
                                        width: 1.5,
                                      )
                                    : BorderSide.none,
                                labelStyle: textTheme.labelMedium?.copyWith(
                                  fontSize: 12.5,
                                  color: palette.onSageSoft,
                                  fontWeight: FontWeight.w600,
                                ),
                                onPressed: (_transcribing || _listeningFallback || _startingMic)
                                    ? null
                                    : () => _appendQuickTag(chip.$2),
                              ),
                          ],
                        ),
                      ],
                    ),
              ),
            ],
          ),
        ),
        PrimaryCta(
          label: 'Tạo bản nháp',
          icon: Icons.auto_awesome_rounded,
          onPressed: (_transcribing ||
                  _listeningFallback ||
                  _startingMic ||
                  _text.text.trim().isEmpty)
              ? null
              : () => Navigator.pop(context, _text.text.trim()),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          child: Row(
            children: [
              stepPreviewItem(
                index: 1,
                icon: Icons.inbox_outlined,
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
    final highContrast = MediaQuery.highContrastOf(context);
    final (bg, fg) = switch (tone) {
      MelbelCardTone.sage => (
          palette.sageSoft,
          palette.onSageSoft,
        ),
      MelbelCardTone.amber => (
          palette.amberSoft,
          palette.onAmberSoft,
        ),
      MelbelCardTone.neutral => (
          palette.surface,
          palette.onSurface,
        ),
      _ => (
          palette.mutedSurface,
          palette.onSurface,
        ),
    };
    final effectiveFg = onPressed == null ? palette.onSurfaceVariant : fg;

    return Tooltip(
      message: tooltip,
      child: Material(
        color: bg,
        shape: StadiumBorder(
          side: highContrast
              ? BorderSide(color: palette.controlOutline, width: 1.5)
              : BorderSide.none,
        ),
        clipBehavior: Clip.antiAlias,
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

class _QuickTypeThoughtSheet extends StatefulWidget {
  const _QuickTypeThoughtSheet();

  @override
  State<_QuickTypeThoughtSheet> createState() => _QuickTypeThoughtSheetState();
}

class _QuickTypeThoughtSheetState extends State<_QuickTypeThoughtSheet> {
  final TextEditingController _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final text = _controller.text.trim();
    return SafeArea(
      child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(
          20,
          4,
          20,
          20 + MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'Cất nhanh suy nghĩ',
              style: Theme.of(context).textTheme.titleLarge,
            ),
            const SizedBox(height: 6),
            Text(
              'Gõ nhanh ý tưởng chợt nảy ra rồi quay lại làm tiếp, không bị gián đoạn phiên.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _controller,
              autofocus: true,
              maxLines: 3,
              minLines: 1,
              textCapitalization: TextCapitalization.sentences,
              onChanged: (_) => setState(() {}),
              onSubmitted: (val) {
                if (val.trim().isNotEmpty) {
                  Navigator.pop(context, val.trim());
                }
              },
              decoration: const InputDecoration(
                labelText: 'Nội dung suy nghĩ',
                hintText: 'Ví dụ: Nhớ gửi email cho thầy tối nay…',
              ),
            ),
            const SizedBox(height: 14),
            PrimaryCta(
              label: 'Cất ghi chú',
              icon: Icons.inbox_outlined,
              onPressed:
                  text.isEmpty ? null : () => Navigator.pop(context, text),
            ),
          ],
        ),
      ),
    );
  }
}

class _ActualTimeCorrectionSheet extends StatefulWidget {
  const _ActualTimeCorrectionSheet({
    required this.initialMinutes,
    this.currentActualSeconds,
  });

  final int initialMinutes;
  final int? currentActualSeconds;

  @override
  State<_ActualTimeCorrectionSheet> createState() =>
      _ActualTimeCorrectionSheetState();
}

class _ActualTimeCorrectionSheetState
    extends State<_ActualTimeCorrectionSheet> {
  static const _quickReasons = [
    'Quên bấm kết thúc',
    'Xong sớm hơn dự kiến',
    'Nghỉ giữa chừng',
    'Làm thêm giờ',
  ];

  late final TextEditingController _minutesController = TextEditingController(
    text: widget.initialMinutes.toString(),
  );
  final TextEditingController _reasonController = TextEditingController();

  @override
  void dispose() {
    _minutesController.dispose();
    _reasonController.dispose();
    super.dispose();
  }

  void _nudgeMinutes(int delta) {
    final current =
        int.tryParse(_minutesController.text.trim()) ?? widget.initialMinutes;
    final next = (current + delta).clamp(0, 1440);
    setState(() {
      _minutesController.text = next.toString();
    });
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.melbel;
    final textTheme = Theme.of(context).textTheme;
    final parsedMinutes = int.tryParse(_minutesController.text.trim());
    final reasonText = _reasonController.text.trim();
    final hasValidMinutes = parsedMinutes != null && parsedMinutes >= 0;
    final isValid = hasValidMinutes && reasonText.isNotEmpty;

    return SafeArea(
      child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(
          20,
          4,
          20,
          20 + MediaQuery.viewInsetsOf(context).bottom,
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
              widget.currentActualSeconds != null
                  ? 'Đã ghi nhận: ${formatFocusDuration(widget.currentActualSeconds!)}. '
                      'Chọn nhanh hoặc nhập số phút bạn đã làm thực tế.'
                  : 'Chọn nhanh hoặc nhập số phút bạn đã làm thực tế.',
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
                    label: Text('${delta > 0 ? '+' : ''}${delta}p'),
                    onPressed: () => _nudgeMinutes(delta),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _minutesController,
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                labelText: 'Số phút làm thực tế',
                suffixText: 'phút',
                errorText: _minutesController.text.isNotEmpty && !hasValidMinutes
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
                for (final preset in _quickReasons)
                  ChoiceChip(
                    label: Text(preset),
                    selected: reasonText == preset,
                    onSelected: (_) => setState(() {
                      _reasonController.text = preset;
                    }),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _reasonController,
              maxLines: 2,
              textCapitalization: TextCapitalization.sentences,
              onChanged: (_) => setState(() {}),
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
                  ? () => Navigator.of(context).pop(
                        (minutes: parsedMinutes, reason: reasonText),
                      )
                  : null,
            ),
            const SizedBox(height: 4),
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Hủy'),
            ),
          ],
        ),
      ),
    );
  }
}
