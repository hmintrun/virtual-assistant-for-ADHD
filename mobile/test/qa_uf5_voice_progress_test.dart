import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/models/focus_session_model.dart';
import 'package:proplan_va/providers/focus_provider.dart';
import 'package:proplan_va/repositories/local_run_repository.dart';
import 'package:proplan_va/screens/focus_review_screens.dart';
import 'package:proplan_va/screens/focus_screen.dart';
import 'package:proplan_va/services/voice_service.dart';
import 'package:proplan_va/services/voice_playback_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _spoken = 'Mình mới làm xong một nửa, chưa có xong.';

class _Playback extends Fake implements VoicePlaybackService {
  final spoken = <String>[];
  @override
  bool get isSpeaking => false;
  @override
  Future<VoicePlaybackResult> speakText(String text, {String? voice}) async {
    spoken.add(text);
    return VoicePlaybackResult(VoicePlaybackSource.device, text: text);
  }

  @override
  Future<void> stop() async {}
  @override
  Future<void> dispose() async {}
}

class _Focus extends FocusProvider {
  _Focus([VoicePlaybackService? playback])
      : super(repository: InMemoryRunRepository(), voicePlayback: playback);
  final answers = <(String, String?, bool?)>[];
  @override
  bool get canAnswerCheckIn => true;
  @override
  FocusStage get stage => FocusStage.ended;
  @override
  int get actualWorkSeconds => 174;
  @override
  final session = FocusSessionInfo(
    sessionId: 'qa',
    taskTitle: 'Ôn thi',
    stepTitle: 'Làm bài tập',
    scheduledStart: DateTime(2026, 12, 14, 14, 30),
    scheduledEnd: DateTime(2026, 12, 14, 15, 11),
    workSeconds: 36 * 60,
    restSeconds: 5 * 60,
    microTaskText: 'Mở vở',
    segments: const [],
  );
  @override
  Future<void> answerCheckIn(
    String outcome, {
    String? skipScope,
    String? remainingNote,
    bool? stepCompleted,
  }) async {
    answers.add((outcome, remainingNote, stepCompleted));
  }
}

class _Speech extends Fake implements OnDeviceSpeechService {
  late void Function(String, bool) emit;
  @override
  Future<bool> start({
    required void Function(String, bool) onWords,
    required void Function(String) onError,
    required VoidCallback onDone,
    void Function(double)? onSoundLevel,
  }) async {
    emit = onWords;
    return true;
  }

  @override
  Future<void> dispose() async {}
  @override
  Future<void> cancel() async {}
}

Future<(_Focus, _Speech)> _show(WidgetTester tester, [_Playback? playback]) async {
  SharedPreferences.setMockInitialValues({});
  tester.view.physicalSize = const Size(390, 845);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final focus = _Focus(playback);
  final speech = _Speech();
  addTearDown(focus.dispose);
  await tester.pumpWidget(ChangeNotifierProvider<FocusProvider>.value(
    value: focus,
    child: MaterialApp(
      theme: MelbelTheme.themeFor(isDark: true),
      home: FocusScreen(checkInSpeech: speech),
    ),
  ));
  await tester.pumpAndSettle();
  return (focus, speech);
}

void main() {
  group('#201 · kết quả phải nói về chính phiên này', () {
    for (final context in [
      'Trưởng nhóm',
      'Bạn An',
      'Người ngồi cạnh mình',
      'Thứ hai tới mình',
      'Tối hôm trước mình',
      'Ban nãy bạn nhắn là mình',
      'Trong ví dụ trên mình',
      'Ở phiên sau mình',
      'Giả dụ mình',
    ]) {
      test('hỏi lại cho mọi kết quả có ngữ cảnh “$context”', () {
        for (final answer in [
          'đã xong rồi',
          'đã hoàn thành phiên này',
          'chưa xong',
          'đang bận việc',
          'có việc đột xuất',
          'bỏ qua phiên này',
          'làm được 50%',
        ]) {
          final words = '$context $answer';
          expect(parseCheckInVoiceOutcome(words), isNull, reason: words);
          expect(isExplicitHalfProgress(words), isFalse, reason: words);
        }
      });
    }

    for (final words in [
      'Mình đã hoàn thành trang 1, đang viết trang 2',
      'Tôi đã hoàn thành nội dung, còn chỉnh sửa',
      'Mình đã xong bước 2, bước 3 còn thiếu',
      'Mình vừa xong rồi mà chưa gửi bài',
      'Mình đã hoàn thành 100% một chương',
      'Mình đã hoàn thành 10% chứ đâu phải 100%',
      'Hôm kia lúc mình bận, bạn gửi tin nhắn',
      'Mình có việc đột xuất vào thứ sáu',
      'Mình bận từ ngày 15',
      'Mình bận, nói thế thôi',
      'Tôi tính hoãn cuộc hẹn với khách',
      'Bỏ qua tin nhắn này giúp tôi',
      'Bỏ qua lời cuối của mình, làm tiếp đi',
      'Hoãn lại là nút nào',
    ]) {
      test('không tự quyết “$words”', () {
        expect(parseCheckInVoiceOutcome(words), isNull);
      });
    }

    for (final entry in {
      'Tui vừa làm xong bài tập này rồi nha!': 'completed',
      'Tớ đã xong công việc 100％': 'completed',
      'Em đã hoàn thành phiên tập trung đúng giờ.': 'completed',
      'Tôi vẫn còn dang dở': 'incomplete',
      'Tôi bị mất kết nối mạng nên chưa làm xong': 'incomplete',
      'Mình có cuộc gọi khẩn cấp, phải dừng lại': 'busy',
      'Tớ phải về vì có việc gấp': 'busy',
      'Cho mình hoãn phiên hiện tại nhé': 'skipped',
    }.entries) {
      test('giữ kết quả rõ “${entry.key}”', () {
        expect(parseCheckInVoiceOutcome(entry.key), entry.value);
      });
    }

    for (final words in [
      'Đồng đội vừa nhắn là đã xong rồi',
      'Mình đã hoàn thành gần hết báo cáo',
      'Chủ nhật tới mình bận việc',
      'Bỏ qua cuộc gọi đó giúp mình',
    ]) {
      testWidgets('hỏi lại một lần và nhận câu sửa cho “$words”', (tester) async {
        final playback = _Playback();
        final (focus, speech) = await _show(tester, playback);
        await tester.tap(find.text('Nói'));
        await tester.pumpAndSettle();
        final firstTurn = speech.emit;
        firstTurn('Mình đã hoàn thành', false);
        await tester.pump();
        expect(focus.answers, isEmpty);
        expect(playback.spoken, isEmpty);

        firstTurn(words, true);
        await tester.pumpAndSettle();
        expect(focus.answers, isEmpty);
        expect(playback.spoken, [checkInVoiceRetryPrompt]);
        expect(find.textContaining(words), findsOneWidget);
        expect(find.text('Bạn muốn bỏ qua thế nào?'), findsNothing);

        await tester.tap(find.text('Nói'));
        await tester.pumpAndSettle();
        firstTurn('Mình có việc đột xuất', true);
        await tester.pump();
        expect(focus.answers, isEmpty);
        speech.emit('Tôi đã hoàn thành', true);
        speech.emit('Tôi đã hoàn thành', true);
        await tester.pumpAndSettle();
        expect(focus.answers, [('completed', null, null)]);
        expect(playback.spoken, [checkInVoiceRetryPrompt]);
      });
    }
  });


  testWidgets('#201 ambiguous final transcript asks once and never submits',
      (tester) async {
    final playback = _Playback();
    final (focus, speech) = await _show(tester, playback);
    await tester.tap(find.text('Nói'));
    await tester.pumpAndSettle();
    speech.emit('Mình có việc gấp', false);
    await tester.pump();
    expect(playback.spoken, isEmpty);
    speech.emit('Gấp, chưa xong', true);
    speech.emit('Mình có việc gấp', true);
    await tester.pumpAndSettle();
    expect(focus.answers, isEmpty);
    expect(playback.spoken, [checkInVoiceRetryPrompt]);
    expect(find.textContaining('Gấp, chưa xong'), findsOneWidget);
  });

  for (final words in [
    'Mình làm được một nửa rồi.',
    'Tôi hoàn thành 50%.',
    'Mình hoàn thành năm mươi phần trăm'
  ]) {
    testWidgets('#206 xác nhận đúng 50% cho "$words"', (tester) async {
      final (focus, speech) = await _show(tester);
      await tester.tap(find.text('Nói'));
      await tester.pumpAndSettle();
      speech.emit(words, true);
      await tester.pumpAndSettle();
      expect(find.textContaining('Đã làm 50%'), findsOneWidget);
      expect(find.text('Còn bao nhiêu việc?'), findsNothing);
      expect(focus.answers, isEmpty);
      await tester.tap(find.text('Ghi nhận tiến độ'));
      await tester.pumpAndSettle();
      expect(focus.answers, [('partial', 'Còn 50% công việc.', null)]);
    });
  }

  for (final words in [
    _spoken,
    'Mình mới làm xong một nửa chưa có xong',
    'Mình làm được một nửa.',
    'Đã làm được 1 nửa rồi ạ',
    'Mình làm được khoảng một nửa bài',
    'Tôi chưa xong, tôi mới làm được một nửa',
    'Mình còn lại một nửa công việc',
    'Còn khoảng một nửa',
    'Mình làm được một nửa nhưng vẫn chưa xong',
    'Chưa có xong',
    'Tui chưa có làm xong đâu',
  ]) {
    test('A3/C4 · nhận câu “$words” là chưa xong', () {
      expect(parseCheckInVoiceOutcome(words), 'incomplete');
    });
  }
  for (final words in [
    'Làm được một nửa chưa?',
    'Làm được một nửa chưa',
    'Mình làm được một nửa hả',
    'Còn khoảng một nửa hay hơn',
    'Làm một nửa',
    'Tôi không làm được một nửa',
    'Có lẽ còn một nửa',
    'Nếu làm được một nửa',
    'Bạn nói mình làm được một nửa',
    'Mình mới làm xong một nửa, ý mình là xong hết rồi',
    'Mình làm được một nửa, có việc đột xuất',
    'Còn khoảng một nửa. Bỏ qua.',
    'Mình chưa có xong hông',
    'Mình làm được một nửa, chưa có xong?',
    '“Chưa có xong”',
    '“Tôi đã hoàn thành”',
    '“$_spoken”',
    'Mình mới làm xong 2 trong 5 câu',
    'Hoàn thành 1 nửa',
    'Mình chỉ mới xong 50%',
    'Mình chưa làm xong một nửa',
    'Làm được một nửa tiếng',
  ]) {
    test('A3 · chưa rõ, không tự chọn “$words”', () {
      expect(parseCheckInVoiceOutcome(words), isNull);
    });
  }
  testWidgets('B4/C3 · mic chính, phân biệt cả phiên, nghỉ và thực tế',
      (tester) async {
    await _show(tester);
    final mic = find.byKey(const ValueKey('checkin-primary-mic'));
    final size = tester.getSize(mic);
    expect(size.height, greaterThanOrEqualTo(56));
    expect(size.width, greaterThan(300));
    expect(find.byTooltip('Trả lời bằng giọng nói'), findsOneWidget);
    expect(find.text('Cả phiên 41 phút · Nghỉ 5 phút'), findsOneWidget);
    expect(find.text('Đã tập trung 2 phút 54 giây trên 36 phút dự kiến'),
        findsOneWidget);
    expect(tester.takeException(), isNull);
  });
  for (final choice in ['Còn khoảng nửa', 'Còn ít', 'Còn nhiều', 'Quay lại']) {
    testWidgets('C4 · “$_spoken” cho phép chọn $choice trước khi gửi',
        (tester) async {
      final (focus, speech) = await _show(tester);
      await tester.tap(find.text('Nói'));
      await tester.pumpAndSettle();
      speech.emit(_spoken, false);
      await tester.pump();
      expect(find.byType(UnfinishedReviewScreen), findsNothing);
      speech.emit(_spoken, true);
      await tester.pumpAndSettle();
      expect(focus.answers, isEmpty);
      final chip = find.widgetWithText(ChoiceChip, 'Còn khoảng nửa');
      expect(tester.widget<ChoiceChip>(chip).selected, isTrue);
      expect(find.text('Còn bao nhiêu việc?'), findsNothing);
      if (choice == 'Quay lại') {
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        expect(focus.answers, isEmpty);
        await tester.tap(find.text('Chưa xong'));
        await tester.pumpAndSettle();
        expect(tester.widget<ChoiceChip>(chip).selected, isFalse);
        return;
      }
      if (choice != 'Còn khoảng nửa') {
        await tester.tap(find.widgetWithText(ChoiceChip, choice));
        await tester.pump();
      }
      expect(focus.answers, isEmpty);
      await tester.tap(find.text('Ghi nhận tiến độ'));
      await tester.pumpAndSettle();
      expect(focus.answers, [
        if (choice == 'Còn khoảng nửa')
          ('partial', 'Còn 50% công việc.', null)
        else
          ('incomplete', choice, null),
      ]);
    });
  }
}
