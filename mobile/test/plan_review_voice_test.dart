import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:proplan_va/models/planning_models.dart';
import 'package:proplan_va/providers/task_provider.dart';
import 'package:proplan_va/screens/candidate_review_screen.dart';
import 'package:proplan_va/screens/task_summary_screen.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/services/plan_voice_intent.dart';
import 'package:proplan_va/services/plan_voice_summary.dart';

/// Phương án vừa tạo: [fresh] = true → màn duyệt được phép tự đọc 1 lần.
class _FreshTask extends TaskProvider {
  _FreshTask(this.candidate, {this.fresh = true});

  @override
  PlanCandidateModel candidate;
  bool fresh;

  final List<String> instructions = [];
  final List<String> draftInstructions = [];
  PlanCandidateModel? nextCandidate;
  Object? adjustError;
  String? draftReply;
  DateTime? nextDeadline;

  DateTime? currentDeadline;

  @override
  DateTime? get deadline => currentDeadline;

  /// null → tóm tắt đã đổi (màn Kế hoạch đưa về Tóm tắt); khác null → không
  /// đổi, chuỗi là câu AI hỏi lại ('no_change' = không có câu hỏi).
  @override
  Future<({bool changed, String? question})> reviseDraftByInstruction(
      String instruction) async {
    draftInstructions.add(instruction);
    if (draftReply == null && nextDeadline != null) currentDeadline = nextDeadline;
    notifyListeners();
    return draftReply == null
        ? (changed: true, question: null)
        : (changed: false, question: draftReply == 'no_change' ? null : draftReply);
  }
  int confirms = 0;

  @override
  Future<void> adjustCandidateByInstruction(String instruction) async {
    instructions.add(instruction);
    if (adjustError != null) throw adjustError!;
    if (nextCandidate != null) candidate = nextCandidate!;
    fresh = true;
    notifyListeners();
  }

  @override
  Future<void> confirmCandidateOnBackend({bool allowPartial = false}) async {
    confirms++;
    throw const ApiException('giả lập: không chuyển màn');
  }

  @override
  bool takeCandidateAnnouncement(PlanCandidateModel candidate) {
    final result = fresh;
    fresh = false;
    return result;
  }
}

/// Giả lập mic: test gọi [say] để "nói" một câu.
class _FakeListener implements PlanCommandListener {
  void Function(String words, bool isFinal)? _onWords;
  int starts = 0;

  void say(String words) => _onWords?.call(words, true);

  @override
  Future<bool> start({
    required void Function(String words, bool isFinal) onWords,
    required void Function(String message) onError,
    required void Function() onDone,
  }) async {
    starts++;
    _onWords = onWords;
    return true;
  }

  @override
  Future<void> stop() async {}

  @override
  Future<void> dispose() async {}
}

/// Loa dừng chậm: [stop] chỉ xong khi test gọi [finishStop].
class _SlowStopSpeaker extends _FakeSpeaker {
  Completer<void>? pending;

  void finishStop() {
    final p = pending;
    if (p != null && !p.isCompleted) p.complete();
  }

  @override
  Future<void> stop() {
    stops++;
    final current = pending;
    // Mọi lần gọi stop() trong lúc đang dừng chờ chung một lần dừng.
    if (current != null && !current.isCompleted) return current.future;
    return (pending = Completer<void>()).future;
  }
}

class _FakeSpeaker implements PlanSpeaker {
  final List<String> spoken = [];
  int stops = 0;

  @override
  Future<void> speak(String text) async => spoken.add(text);

  final List<String> prefetched = [];

  @override
  Future<void> stop() async => stops++;

  @override
  Future<void> prefetch(String text) async => prefetched.add(text);
}

PlanCandidateModel _candidate({bool feasible = true, int deficit = 0}) {
  final start = DateTime.now().add(const Duration(hours: 2));
  return PlanCandidateModel.fromJson({
    'candidate_id': 'cand-voice',
    'review_revision': 1,
    'stale': false,
    'feasibility': {
      'status': feasible ? 'feasible' : 'infeasible',
      'deficit_seconds': deficit,
    },
    'steps': [
      {
        'client_step_key': 's1',
        'title': 'Đọc đề',
        'estimated_base_seconds': 1500,
      },
      {
        'client_step_key': 's2',
        'title': 'Làm bài',
        'estimated_base_seconds': 1500,
      },
    ],
    'sessions': [
      {
        'client_step_key': 's1',
        'scheduled_start': start.toIso8601String(),
        'scheduled_end':
            start.add(const Duration(minutes: 25)).toIso8601String(),
        'work_seconds': 1500,
        'rest_seconds': 300,
        'micro_task_text': 'Mở vở',
      },
    ],
  });
}

Future<void> _pump(
    WidgetTester tester, TaskProvider task, PlanSpeaker speaker,
    {PlanCommandListener? listener}) {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  return tester.pumpWidget(ChangeNotifierProvider<TaskProvider>.value(
    value: task,
    child: MaterialApp(
        home: CandidateReviewScreen(speaker: speaker, listener: listener)),
  ));
}

void main() {
  group('PlanVoiceIntentParser', () {
    void expectIntent(String text, PlanVoiceIntent intent) =>
        expect(PlanVoiceIntentParser.classify(text), intent, reason: text);

    test('đồng ý ngắn → chốt', () {
      for (final text in [
        'ok',
        'Oke',
        'ổn rồi',
        'Ổn rồi, chốt đi',
        'được rồi',
        'chốt luôn',
        'đồng ý',
        'đúng rồi',
        'tôi thấy ổn',
        'xác nhận',
        'ừ',
      ]) {
        expectIntent(text, PlanVoiceIntent.confirm);
      }
    });

    test('để sau', () {
      for (final text in ['để sau', 'lát nữa nhé', 'Để lúc khác']) {
        expectIntent(text, PlanVoiceIntent.later);
      }
    });

    test('yêu cầu sửa → gửi AI', () {
      for (final text in [
        'dời bước 2 sang tối mai',
        'bước 1 làm 40 phút thôi',
        'ok nhưng chuyển bước ba lên sáng mai',
        'tách bước viết thành hai phần',
        'xếp lại',
        'làm sớm hơn một chút',
        'không được, dời sang chiều nay',
      ]) {
        expectIntent(text, PlanVoiceIntent.adjust);
      }
    });

    test('chê mà không nói sửa gì → hỏi cụ thể', () {
      for (final text in ['không ổn', 'chưa được', 'không']) {
        expectIntent(text, PlanVoiceIntent.needsDetail);
      }
    });

    test('đổi hạn / giờ rảnh / sớm hơn → sửa tóm tắt UF1', () {
      for (final text in [
        'nới hạn thêm 1 ngày',
        'gia hạn tới thứ bảy',
        'đôn lịch lên sớm hơn',
        'thêm giờ rảnh 7 giờ sáng mai',
        'làm muộn hơn chút',
      ]) {
        expect(PlanVoiceIntentParser.touchesDraft(text), isTrue, reason: text);
      }
      for (final text in [
        'tách bước 2 thành hai phần',
        'bước 1 làm 40 phút',
        'thêm bước dọn bàn',
      ]) {
        expect(PlanVoiceIntentParser.touchesDraft(text), isFalse, reason: text);
      }
    });

    test('đọc phạm vi ngay trên máy (AI lỗi vẫn ghi được)', () {
      expect(PlanVoiceIntentParser.scopeFrom('Phạm vi là chương 1 và 2'),
          'chương 1 và 2');
      expect(
          PlanVoiceIntentParser.scopeFrom(
              'phạm vi 5 trang Word, hạn chót tối thứ bảy'),
          '5 trang Word');
      expect(PlanVoiceIntentParser.scopeFrom('hạn chót 9 giờ tối'), isNull);
    });

    test('"tạo phương án đi" → đi tiếp', () {
      expectIntent('tạo phương án đi', PlanVoiceIntent.confirm);
      expectIntent('tiếp tục', PlanVoiceIntent.confirm);
    });

    test('câu hỏi / có vế "nhưng" / phủ định trước hành động → không chốt nhầm '
        '(red-team UI-01)', () {
      expectIntent('có chốt được à', PlanVoiceIntent.unclear);
      expectIntent('chốt được không', PlanVoiceIntent.unclear);
      expectIntent('ổn chưa', PlanVoiceIntent.unclear);
      expectIntent('chốt luôn hả?', PlanVoiceIntent.unclear);
      expectIntent('xếp lịch đi nhưng đổi hạn sang thứ sáu',
          PlanVoiceIntent.adjust);
      expectIntent('chốt hết trừ bước 2', PlanVoiceIntent.adjust);
      expectIntent('để sau nhưng dời bước 1 sang mai', PlanVoiceIntent.adjust);
      expect(PlanVoiceIntentParser.classify('đừng để sau'),
          isNot(PlanVoiceIntent.later));
      expect(PlanVoiceIntentParser.classify('đừng chốt'),
          isNot(PlanVoiceIntent.confirm));
      expectIntent('chốt đi mà', PlanVoiceIntent.confirm);
    });

    test('review PR #53: xưng hô/viết tắt cuối câu, từ nối, phủ định có từ đệm',
        () {
      for (final text in [
        'chốt hả bạn',
        'chốt à bạn',
        'có chốt được k',
        'để sau có được không bạn',
        'xếp được không nhé',
      ]) {
        expect(PlanVoiceIntentParser.classify(text),
            isNot(anyOf(PlanVoiceIntent.confirm, PlanVoiceIntent.later)),
            reason: text);
      }
      for (final text in [
        'xếp lịch đi mà đổi hạn sang thứ sáu',
        'xếp lịch đi rồi sửa bước 2',
        'ok nếu còn chỗ',
        'để sau và sửa lại',
      ]) {
        expectIntent(text, PlanVoiceIntent.adjust);
      }
      for (final text in [
        'đừng vội chốt',
        'không phải để sau',
        'chớ để sau',
        'đừng tạo phương án',
        'chưa tiếp tục',
      ]) {
        expect(PlanVoiceIntentParser.classify(text),
            isNot(anyOf(PlanVoiceIntent.confirm, PlanVoiceIntent.later)),
            reason: text);
      }
      expect(PlanVoiceIntentParser.classify('liệu có ổn'),
          isNot(PlanVoiceIntent.confirm));
      expect(PlanVoiceIntentParser.classify('có nên chốt không'),
          isNot(PlanVoiceIntent.confirm));
      expectIntent('mai tính', PlanVoiceIntent.later);
      expectIntent('vâng', PlanVoiceIntent.confirm);
      expectIntent('dạ được', PlanVoiceIntent.confirm);
      // Không làm hỏng câu đồng ý/để sau bình thường.
      expectIntent('đúng rồi, chốt đi', PlanVoiceIntent.confirm);
      expectIntent('ổn rồi chốt luôn nha', PlanVoiceIntent.confirm);
      expectIntent('để mai tính', PlanVoiceIntent.later);
    });

    test('bảng hồi quy ~60 câu nói thật (khóa hành vi parser)', () {
      const table = <String, PlanVoiceIntent>{
        'ok': PlanVoiceIntent.confirm,
        'oke luôn': PlanVoiceIntent.confirm,
        'chốt luôn đi bạn': PlanVoiceIntent.confirm,
        'ừ chốt': PlanVoiceIntent.confirm,
        'ok chốt đi bạn ơi': PlanVoiceIntent.confirm,
        'xác nhận giúp mình': PlanVoiceIntent.confirm,
        'thôi chốt đi': PlanVoiceIntent.confirm,
        'quá ổn': PlanVoiceIntent.confirm,
        'tạo phương án đi': PlanVoiceIntent.confirm,
        'để tối tính': PlanVoiceIntent.later,
        'thôi để sau đi': PlanVoiceIntent.later,
        'lúc khác nhé': PlanVoiceIntent.later,
        'xem sau nhé': PlanVoiceIntent.later,
        'chốt chưa': PlanVoiceIntent.unclear,
        'ok không': PlanVoiceIntent.unclear,
        'ổn không bạn': PlanVoiceIntent.unclear,
        'được chưa nhỉ': PlanVoiceIntent.unclear,
        'chốt luôn được ko': PlanVoiceIntent.unclear,
        'không chốt': PlanVoiceIntent.needsDetail,
        'đừng chốt vội': PlanVoiceIntent.needsDetail,
        'không cần': PlanVoiceIntent.needsDetail,
        'chưa ổn lắm': PlanVoiceIntent.needsDetail,
        'chốt đi nhưng bước 2 ngắn lại': PlanVoiceIntent.adjust,
        'ok mà dời bước 1': PlanVoiceIntent.adjust,
        'ok trừ bước 3': PlanVoiceIntent.adjust,
        'chốt sau khi sửa bước 2': PlanVoiceIntent.adjust,
        'cho mình làm buổi sáng': PlanVoiceIntent.adjust,
        'thêm nghỉ giữa giờ': PlanVoiceIntent.adjust,
        'gộp bước 1 và 2': PlanVoiceIntent.adjust,
        'tạo phương án nhưng thêm giờ rảnh tối nay': PlanVoiceIntent.adjust,
        'hả': PlanVoiceIntent.unclear,
        'alo': PlanVoiceIntent.unclear,
      };
      table.forEach(expectIntent);
    });

    test('rỗng / quá ngắn → chưa rõ', () {
      expectIntent('', PlanVoiceIntent.unclear);
      expectIntent('  à ', PlanVoiceIntent.unclear);
    });
  });

  test('sửa hạn bằng giọng giữ các bước KÈM thời lượng cho lần tạo lại (UI-04)', () {
    expect(
      TaskProvider.stepProposalFrom(_candidate()),
      'Bước 1: Đọc đề (khoảng 25 phút)\nBước 2: Làm bài (khoảng 25 phút)',
    );
    expect(TaskProvider.stepProposalFrom(null), isNull);
    final withOutput = PlanCandidateModel.fromJson({
      ..._candidate().raw,
      'steps': [
        {
          'client_step_key': 's1',
          'title': 'Viết mở bài',
          'estimated_base_seconds': 1200,
          'expected_output': '1 đoạn 5 câu',
        },
      ],
      'sessions': const [],
    });
    expect(TaskProvider.stepProposalFrom(withOutput),
        'Bước 1: Viết mở bài (khoảng 20 phút) — đầu ra: 1 đoạn 5 câu',
        reason: 'lấy thời lượng gốc (không cần đã xếp phiên) + giữ đầu ra');
  });

  group('PlanVoiceSummary.changes', () {
    final now = DateTime(2026, 12, 9, 8);
    test('chỉ đọc bước đổi giờ + hỏi lại', () {
      final text = PlanVoiceSummary.changes(
        before: [
          (key: 'a', title: 'Đọc đề', start: DateTime(2026, 12, 9, 9), minutes: 25),
          (key: 'b', title: 'Làm bài', start: DateTime(2026, 12, 9, 10), minutes: 25),
        ],
        after: [
          (key: 'a', title: 'Đọc đề', start: DateTime(2026, 12, 9, 9), minutes: 25),
          (key: 'b', title: 'Làm bài', start: DateTime(2026, 12, 10, 20), minutes: 25),
        ],
        feasible: true,
        now: now,
      );
      expect(text,
          'Mình sửa xong rồi nè. Bước hai, Làm bài, lúc 20 giờ ngày mai. Bạn thấy ổn không?');
    });

    test('không có gì đổi → nói thật và hỏi cụ thể', () {
      final steps = [
        (key: 'a', title: 'Đọc đề', start: DateTime(2026, 12, 9, 9), minutes: 25),
      ];
      expect(
        PlanVoiceSummary.changes(
            before: steps, after: steps, feasible: true, now: now),
        startsWith('Mình chưa thấy kế hoạch thay đổi.'),
      );
    });
  });

  group('PlanVoiceSummary.callName', () {
    test('tên tiếng Việt → gọi bằng chữ cuối', () {
      expect(PlanVoiceSummary.callName('Lê Quang Khải'), 'Khải');
      expect(PlanVoiceSummary.callName('  an  '), 'An');
    });

    test('tài khoản dev / không tên / có số → null (gọi "bạn")', () {
      expect(PlanVoiceSummary.callName(null), isNull);
      expect(PlanVoiceSummary.callName(''), isNull);
      expect(PlanVoiceSummary.callName('Tài khoản của bạn'), isNull);
      expect(PlanVoiceSummary.callName('User A (Dev/Test)'), isNull);
      expect(PlanVoiceSummary.callName('kai123'), isNull);
    });
  });

  group('PlanVoiceSummary.build', () {
    final now = DateTime(2026, 12, 8, 9, 0);

    test('đủ giờ: chào tên, đọc từng bước kèm giờ tự nhiên, hỏi ổn không', () {
      final text = PlanVoiceSummary.build(
        displayName: 'Lê Quang Khải',
        taskTitle: 'Ôn tập toán',
        steps: [
          (title: 'Đọc đề', start: DateTime(2026, 12, 8, 9, 36)),
          (title: 'Làm bài', start: DateTime(2026, 12, 8, 10, 30)),
          (title: 'Dò lại', start: DateTime(2026, 12, 9, 8, 0)),
        ],
        deadline: DateTime(2026, 12, 9, 23, 0),
        feasible: true,
        now: now,
      );
      expect(
        text,
        'Chào Khải! Mình đã chia Ôn tập toán thành 3 bước nè. '
        'Bước một, Đọc đề, lúc 9 giờ 36 hôm nay. '
        'Bước hai, Làm bài, lúc 10 giờ 30. '
        'Bước ba, Dò lại, lúc 8 giờ ngày mai. '
        'Vẫn kịp trước 23 giờ ngày mai. Bạn thấy ổn không?',
      );
      expect(text, isNot(contains('09:36')));
    });

    test('nhiều hơn 4 bước: đọc 3 bước đầu + "và N bước nữa"', () {
      final text = PlanVoiceSummary.build(
        displayName: null,
        taskTitle: 'Đồ án',
        steps: [
          for (var i = 1; i <= 6; i++) (title: 'Phần $i', start: null),
        ],
        feasible: true,
        now: now,
      );
      expect(text, contains('Bước ba, Phần 3.'));
      expect(text, isNot(contains('Phần 4')));
      expect(text, contains('Và 3 bước nữa ở bên dưới.'));
    });

    test('thiếu giờ: báo số phút thiếu, gợi ý nới hạn — không trách móc', () {
      final text = PlanVoiceSummary.build(
        displayName: null,
        taskTitle: 'Báo cáo',
        steps: [(title: 'Viết', start: DateTime(2026, 12, 9, 8, 0))],
        feasible: false,
        deficitMinutes: 20,
        now: now,
      );
      expect(text, startsWith('Chào bạn!'));
      expect(text, contains('8 giờ ngày mai'));
      expect(text, contains('thiếu khoảng 20 phút'));
      expect(text, isNot(contains('Bạn thấy ổn không?')));
    });
  });

  group('CandidateReviewScreen — giọng Melbel & nút bấm', () {
    testWidgets(
        'phương án mới → tự đọc đúng 1 lần, đọc từng bước, bong bóng chỉ 1 câu',
        (tester) async {
      final task = _FreshTask(_candidate());
      addTearDown(task.dispose);
      final speaker = _FakeSpeaker();
      await _pump(tester, task, speaker);
      await tester.pumpAndSettle();

      expect(speaker.spoken, hasLength(1));
      // Bong bóng chỉ 1 câu ngắn; Melbel đọc chi tiết từng bước.
      expect(find.text('Mình chia xong rồi nè'), findsOneWidget);
      expect(find.text(speaker.spoken.single), findsNothing);
      expect(speaker.spoken.single, contains('2 bước'));
      expect(speaker.spoken.single, contains('Bước một, Đọc đề'));
      expect(speaker.spoken.single, contains('Bước hai, Làm bài'));

      // Rebuild (vd. provider notify) không đọc lại.
      task.notifyListeners();
      await tester.pumpAndSettle();
      expect(speaker.spoken, hasLength(1));
    });

    testWidgets('mở lại từ Trang chủ (không phải phương án mới) → không tự đọc',
        (tester) async {
      final task = _FreshTask(_candidate(), fresh: false);
      addTearDown(task.dispose);
      final speaker = _FakeSpeaker();
      await _pump(tester, task, speaker);
      await tester.pumpAndSettle();
      expect(speaker.spoken, isEmpty);

      // Nút loa vẫn cho nghe lại.
      await tester.tap(find.byKey(const ValueKey('plan-voice-toggle')));
      await tester.pumpAndSettle();
      expect(speaker.spoken, hasLength(1));
    });

    testWidgets('3 nút quyết định ghim đáy, luôn bấm được không cần cuộn',
        (tester) async {
      final task = _FreshTask(_candidate(), fresh: false);
      addTearDown(task.dispose);
      await _pump(tester, task, _FakeSpeaker());
      await tester.pumpAndSettle();

      for (final key in [
        'plan-primary-action',
        'plan-voice-command',
        'plan-later'
      ]) {
        expect(find.byKey(ValueKey(key)).hitTestable(), findsOneWidget,
            reason: key);
      }
      // Bước 2 chưa có phiên → nhãn nói rõ chỉ chốt phần đã xếp.
      expect(find.text('Ổn rồi, chốt phần đã xếp lịch'), findsOneWidget);
      expect(find.text('Chỉnh sửa'), findsOneWidget);
      expect(find.text('Để sau'), findsOneWidget);
      // Đã bỏ nút sửa tay; sửa từng bước vẫn qua bút chì.
      expect(find.byKey(const ValueKey('plan-customize')), findsNothing);
      expect(find.byKey(const ValueKey('plan-step-edit-0')), findsOneWidget);
    });

    testWidgets('chạm mic → Melbel im trước khi nghe (mic và loa không chồng)',
        (tester) async {
      final task = _FreshTask(_candidate(), fresh: false);
      addTearDown(task.dispose);
      final speaker = _FakeSpeaker();
      final listener = _FakeListener();
      await _pump(tester, task, speaker, listener: listener);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('plan-voice-toggle')));
      await tester.pump();
      final stopsBefore = speaker.stops;

      await tester.tap(find.byKey(const ValueKey('plan-voice-command')));
      await tester.pump();
      expect(speaker.stops, greaterThan(stopsBefore));
      expect(listener.starts, 1);
      expect(find.text('Đang nghe…'), findsOneWidget);
    });

    testWidgets('nói "ổn rồi chốt đi" → Hoàn tác 5s, hết 5s mới chốt (UI-02)',
        (tester) async {
      final task = _FreshTask(_candidate(), fresh: false);
      addTearDown(task.dispose);
      final speaker = _FakeSpeaker();
      final listener = _FakeListener();
      await _pump(tester, task, speaker, listener: listener);
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('plan-voice-command')));
      await tester.pump();
      listener.say('Ổn rồi, chốt đi');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Bạn nói: “Ổn rồi, chốt đi”'), findsOneWidget);
      expect(find.text('Melbel chốt kế hoạch nhé'), findsOneWidget);
      expect(find.text('Hoàn tác'), findsOneWidget);
      expect(task.confirms, 0, reason: 'chưa ghi lịch trong 5 giây Hoàn tác');
      expect(find.byType(AlertDialog), findsNothing);

      await tester.pump(const Duration(seconds: 5));
      expect(task.confirms, 1);
      await tester.pumpAndSettle();
    });

    testWidgets('chốt bằng giọng rồi bấm Hoàn tác → không ghi lịch',
        (tester) async {
      final task = _FreshTask(_candidate(), fresh: false);
      addTearDown(task.dispose);
      final listener = _FakeListener();
      await _pump(tester, task, _FakeSpeaker(), listener: listener);
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('plan-voice-command')));
      await tester.pump();
      listener.say('chốt');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.tap(find.text('Hoàn tác'));
      await tester.pump(const Duration(seconds: 6));
      expect(task.confirms, 0);
      await tester.pumpAndSettle();
    });

    testWidgets('đang chờ chốt bằng giọng mà mở sheet sửa bước → không tự chốt '
        'khi quay lại (review PR #53)', (tester) async {
      final task = _FreshTask(_candidate(), fresh: false);
      addTearDown(task.dispose);
      final listener = _FakeListener();
      await _pump(tester, task, _FakeSpeaker(), listener: listener);
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('plan-voice-command')));
      await tester.pump();
      listener.say('chốt');
      await tester.pump(const Duration(milliseconds: 500));
      await tester.ensureVisible(find.byKey(const ValueKey('plan-step-edit-0')));
      await tester.tap(find.byKey(const ValueKey('plan-step-edit-0')));
      await tester.pumpAndSettle();
      Navigator.of(tester.element(find.byType(BottomSheet))).pop();
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 6));
      expect(task.confirms, 0);
    });

    testWidgets('hết 5 giây → gỡ SnackBar Hoàn tác rồi mới chốt (cả khi bật '
        'TalkBack, SnackBar có nút không tự tắt)', (tester) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(accessibleNavigation: true);
      addTearDown(
          tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
      final task = _FreshTask(_candidate(), fresh: false);
      addTearDown(task.dispose);
      final listener = _FakeListener();
      await _pump(tester, task, _FakeSpeaker(), listener: listener);
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('plan-voice-command')));
      await tester.pump();
      listener.say('chốt');
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(seconds: 5));
      expect(task.confirms, 1);
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('Melbel chốt kế hoạch nhé'), findsNothing,
          reason: 'không còn nút Hoàn tác sau khi đã chốt');
      // Lưu ý: _FreshTask.confirm ném lỗi nên SnackBar lỗi cũng thay chỗ
      // SnackBar Hoàn tác; test này khóa hành vi cuối, không cô lập riêng
      // lệnh hideCurrentSnackBar().
    });

    testWidgets('app vào nền trong lúc chờ loa dừng → không bật mic', (tester) async {
      final task = _FreshTask(_candidate(), fresh: false);
      addTearDown(task.dispose);
      final speaker = _SlowStopSpeaker();
      final listener = _FakeListener();
      await _pump(tester, task, speaker, listener: listener);
      await tester.pumpAndSettle();
      // Tạo loa (Melbel đang đọc) để bước "chờ loa dừng" thật sự phải chờ.
      await tester.tap(find.byKey(const ValueKey('plan-voice-toggle')));
      await tester.pump();
      speaker.finishStop();
      await tester.pump();

      await tester.tap(find.byKey(const ValueKey('plan-voice-command')));
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      speaker.finishStop();
      speaker.finishStop();
      await tester.pump();
      expect(listener.starts, 0, reason: 'không mở mic khi app đã ở nền');
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      speaker.finishStop();
      await tester.pumpAndSettle();
    });

    testWidgets('câu nói tới muộn sau khi app vào nền → bỏ qua (UI-03)',
        (tester) async {
      final task = _FreshTask(_candidate(), fresh: false);
      addTearDown(task.dispose);
      final listener = _FakeListener();
      await _pump(tester, task, _FakeSpeaker(), listener: listener);
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('plan-voice-command')));
      await tester.pump();
      tester.binding
          .handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      listener.say('chốt');
      await tester.pump(const Duration(seconds: 6));
      expect(task.confirms, 0);
      expect(find.text('Melbel chốt kế hoạch nhé'), findsNothing);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding
          .handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
    });

    testWidgets('nói câu sửa → gửi AI, chỉ đọc phần thay đổi, không hiện thông báo',
        (tester) async {
      final task = _FreshTask(_candidate(), fresh: false);
      addTearDown(task.dispose);
      final moved = DateTime.now().add(const Duration(days: 1, hours: 3));
      final json = {
        'candidate_id': 'cand-voice',
        'review_revision': 2,
        'stale': false,
        'feasibility': {'status': 'feasible', 'deficit_seconds': 0},
        'steps': [
          {'client_step_key': 's1', 'title': 'Đọc đề'},
          {'client_step_key': 's2', 'title': 'Làm bài'},
        ],
        'sessions': [
          {
            'client_step_key': 's1',
            'scheduled_start': moved.toIso8601String(),
            'scheduled_end':
                moved.add(const Duration(minutes: 25)).toIso8601String(),
            'work_seconds': 1500,
            'rest_seconds': 300,
          },
        ],
      };
      task.nextCandidate = PlanCandidateModel.fromJson(json);
      final speaker = _FakeSpeaker();
      final listener = _FakeListener();
      await _pump(tester, task, speaker, listener: listener);
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('plan-voice-command')));
      await tester.pump();
      listener.say('dời bước 1 sang ngày mai');
      await tester.pump();
      await tester.pump();
      expect(task.instructions, ['dời bước 1 sang ngày mai']);
      final said = speaker.spoken.last;
      expect(said, startsWith('Mình sửa xong rồi nè.'));
      expect(said, contains('Bước một, Đọc đề'));
      expect(said, isNot(contains('Chào')), reason: 'không đọc lại cả kế hoạch');
      expect(speaker.spoken.where((t) => t.startsWith('Chào')), isEmpty);

      await tester.pumpAndSettle();
      expect(find.byType(SnackBar), findsNothing);
    });

    testWidgets('nói "nới hạn thêm 1 ngày" → sửa tóm tắt rồi về màn Tóm tắt '
        'để duyệt (UI-04)',
        (tester) async {
      final task = _FreshTask(_candidate(), fresh: false);
      addTearDown(task.dispose);
      task.currentDeadline = DateTime.now().add(const Duration(days: 2));
      task.nextDeadline = DateTime.now().add(const Duration(days: 3));
      final speaker = _FakeSpeaker();
      final listener = _FakeListener();
      await _pump(tester, task, speaker, listener: listener);
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('plan-voice-command')));
      await tester.pump();
      listener.say('nới hạn thêm 1 ngày');
      await tester.pumpAndSettle();
      expect(task.draftInstructions, ['nới hạn thêm 1 ngày']);
      expect(task.instructions, isEmpty, reason: 'không gửi lệnh sửa bước');
      expect(find.byType(CandidateReviewScreen), findsNothing);
      expect(find.byType(TaskSummaryScreen), findsOneWidget);
    });

    testWidgets('nói "đôn lịch lên" mà không có giờ rảnh sớm hơn → Melbel hướng dẫn',
        (tester) async {
      final task = _FreshTask(_candidate(), fresh: false);
      addTearDown(task.dispose);
      task.draftReply = 'no_change';
      final speaker = _FakeSpeaker();
      final listener = _FakeListener();
      await _pump(tester, task, speaker, listener: listener);
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('plan-voice-command')));
      await tester.pump();
      listener.say('đôn lịch lên sớm hơn');
      await tester.pumpAndSettle();
      expect(task.draftInstructions, hasLength(1));
      expect(speaker.spoken.last, PlanVoiceSummary.noDraftChangePrompt);
    });

    testWidgets('Backend báo cần sửa tóm tắt → tự chuyển sang sửa tóm tắt',
        (tester) async {
      final task = _FreshTask(_candidate(), fresh: false);
      addTearDown(task.dispose);
      task.adjustError =
          const ApiException('cần sửa tóm tắt', code: 'DRAFT_UPDATE_REQUIRED');
      task.draftReply = 'no_change';
      final speaker = _FakeSpeaker();
      final listener = _FakeListener();
      await _pump(tester, task, speaker, listener: listener);
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('plan-voice-command')));
      await tester.pump();
      listener.say('cho bước 2 làm vào cuối tuần');
      await tester.pumpAndSettle();
      expect(task.instructions, hasLength(1));
      expect(task.draftInstructions, hasLength(1));
    });

    testWidgets('AI cần hỏi lại → Melbel đọc đúng câu hỏi của Backend',
        (tester) async {
      final task = _FreshTask(_candidate(), fresh: false);
      addTearDown(task.dispose);
      task.adjustError = const ApiException('Bạn muốn tách bước nào?',
          code: 'ADJUSTMENT_REQUIRES_CLARIFICATION');
      final speaker = _FakeSpeaker();
      final listener = _FakeListener();
      await _pump(tester, task, speaker, listener: listener);
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('plan-voice-command')));
      await tester.pump();
      listener.say('tách ra giúp mình');
      await tester.pumpAndSettle();
      expect(speaker.spoken.last, 'Bạn muốn tách bước nào?');
    });

    testWidgets('chê mà chưa nói sửa gì → Melbel hỏi cụ thể, không gọi AI',
        (tester) async {
      final task = _FreshTask(_candidate(), fresh: false);
      addTearDown(task.dispose);
      final speaker = _FakeSpeaker();
      final listener = _FakeListener();
      await _pump(tester, task, speaker, listener: listener);
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('plan-voice-command')));
      await tester.pump();
      listener.say('không ổn lắm');
      await tester.pumpAndSettle();
      expect(speaker.spoken.last, PlanVoiceSummary.needsDetailPrompt);
      expect(task.instructions, isEmpty);
    });

    testWidgets('thiếu giờ → nút chính đổi thành nới hạn / thêm giờ rảnh',
        (tester) async {
      final task = _FreshTask(_candidate(feasible: false, deficit: 1200));
      addTearDown(task.dispose);
      final speaker = _FakeSpeaker();
      await _pump(tester, task, speaker);
      await tester.pumpAndSettle();

      expect(find.text('Nới hạn hoặc thêm giờ rảnh'), findsOneWidget);
      expect(find.textContaining('Ổn rồi, chốt'), findsNothing);
      expect(speaker.spoken.single, contains('thiếu khoảng 20 phút'));
    });

    testWidgets('màn 320x640 chữ 1.3x: không tràn, nút chốt vẫn thấy',
        (tester) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final task = _FreshTask(_candidate(), fresh: false);
      addTearDown(task.dispose);
      await tester.pumpWidget(ChangeNotifierProvider<TaskProvider>.value(
        value: task,
        child: MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(
              size: Size(320, 640),
              textScaler: TextScaler.linear(1.3),
            ),
            child: CandidateReviewScreen(speaker: _FakeSpeaker()),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('plan-primary-action')).hitTestable(),
          findsOneWidget);
    });

    testWidgets('tải sẵn audio đúng câu sẽ đọc → mở màn phát ngay từ cache',
        (tester) async {
      final speaker = _FakeSpeaker();
      CandidateReviewScreen.debugDefaultSpeaker = speaker;
      addTearDown(() => CandidateReviewScreen.debugDefaultSpeaker = null);
      final task = _FreshTask(_candidate());
      addTearDown(task.dispose);
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      late BuildContext launcher;
      await tester.pumpWidget(ChangeNotifierProvider<TaskProvider>.value(
        value: task,
        child: MaterialApp(
          home: Builder(builder: (context) {
            launcher = context;
            return const SizedBox();
          }),
        ),
      ));
      // Giống TaskSummaryScreen: AI trả phương án → tải sẵn → chuyển màn.
      CandidateReviewScreen.prefetchVoice(launcher);
      expect(speaker.prefetched, hasLength(1));
      expect(speaker.spoken, isEmpty);

      Navigator.of(launcher).push(MaterialPageRoute<void>(
          builder: (_) => const CandidateReviewScreen()));
      await tester.pumpAndSettle();
      expect(speaker.spoken, [speaker.prefetched.single]);
    });

    testWidgets('dòng bước: 1 dòng giờ "từ – tới", nút bút chì, không mở rộng',
        (tester) async {
      final candidate = _candidate();
      final task = _FreshTask(candidate, fresh: false);
      addTearDown(task.dispose);
      await _pump(tester, task, _FakeSpeaker());
      await tester.pumpAndSettle();

      final session = candidate.sessions.first;
      final now = DateTime.now();
      final startDt =
          DateTime.parse(session['scheduled_start'] as String).toLocal();
      final endDt =
          DateTime.parse(session['scheduled_end'] as String).toLocal();
      String hm(DateTime t) =>
          '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
      String shortSlot(DateTime t) {
        final sameDay =
            t.year == now.year && t.month == now.month && t.day == now.day;
        return sameDay
            ? hm(t)
            : '${t.day.toString().padLeft(2, '0')}/${t.month.toString().padLeft(2, '0')} ${hm(t)}';
      }

      final sameEndDay = endDt.year == startDt.year &&
          endDt.month == startDt.month &&
          endDt.day == startDt.day;
      final range =
          '${shortSlot(startDt)} – ${sameEndDay ? hm(endDt) : shortSlot(endDt)}';
      await tester.dragUntilVisible(
          find.text(range), find.byType(ListView), const Offset(0, -200));
      expect(find.text(range), findsOneWidget);
      expect(find.byIcon(Icons.expand_more_rounded), findsNothing);
      expect(find.textContaining('gồm đệm'), findsNothing);

      await tester.tap(find.byKey(const ValueKey('plan-step-edit-0')));
      await tester.pumpAndSettle();
      expect(find.text('Chỉnh bước kế hoạch'), findsOneWidget);
    });
  });
}
