import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/models/focus_session_model.dart';
import 'package:proplan_va/providers/focus_provider.dart';
import 'package:proplan_va/repositories/local_run_repository.dart';
import 'package:proplan_va/screens/focus_screen.dart';
import 'package:proplan_va/screens/support_screens.dart';
import 'package:proplan_va/services/voice_service.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Focus extends FocusProvider {
  _Focus() : super(repository: InMemoryRunRepository());
  @override
  bool get canAnswerCheckIn => true;
  @override
  FocusStage get stage => FocusStage.ended;
  @override
  FocusSessionInfo get session => _session;
  final _session = FocusSessionInfo(
    sessionId: 'session',
    taskTitle: 'Ôn tập',
    stepTitle: 'Đọc bài',
    scheduledStart: DateTime(2026, 12, 14, 9),
    scheduledEnd: DateTime(2026, 12, 14, 9, 25),
    workSeconds: 1500,
    restSeconds: 0,
    isLastSessionOfStep: true,
    microTaskText: 'Mở vở',
    segments: const [],
  );
}

class _Speech extends Fake implements OnDeviceSpeechService {
  late void Function(String, bool) words;
  late void Function(String) fail;
  late VoidCallback done;
  void Function()? duringStart;
  void Function()? duringStop;
  @override
  Future<bool> start({
    required void Function(String words, bool isFinal) onWords,
    required void Function(String message) onError,
    required void Function() onDone,
    void Function(double level)? onSoundLevel,
  }) async {
    words = onWords;
    fail = onError;
    done = onDone;
    duringStart?.call();
    return true;
  }

  @override
  Future<void> finishListening() async => duringStop?.call();
  @override
  Future<void> stop() async => duringStop?.call();
  @override
  Future<void> cancel() async {}
  @override
  Future<void> dispose() async {}
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  Future<_Speech> startCheckIn(WidgetTester tester) async {
    final focus = _Focus();
    addTearDown(focus.dispose);
    final mic = _Speech();
    await tester.pumpWidget(ChangeNotifierProvider<FocusProvider>.value(
      value: focus,
      child: MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: FocusScreen(checkInSpeech: mic),
      ),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Nói'));
    await tester.pumpAndSettle();
    expect(find.text('Dừng'), findsOneWidget);
    return mic;
  }

  for (final event in [
    'done',
    'error',
    'stop',
    'stop-error',
    'stop-correction',
    'empty-final'
  ]) {
    testWidgets('UF5 bỏ kết quả tạm khi $event', (tester) async {
      final mic = await startCheckIn(tester);
      mic.words('Hoàn thành', false);
      switch (event) {
        case 'done':
          mic.done();
        case 'error':
          mic.fail('error_no_match');
        case 'empty-final':
          mic.words('', true);
        default:
          mic.duringStop = () {
            if (event == 'stop-error') throw StateError('Mic đóng sớm');
            if (event == 'stop-correction') mic.words('Hoàn thành chưa?', true);
          };
          await tester.tap(find.text('Dừng'));
      }
      await tester.pumpAndSettle();
      // Callback trễ sau khi đóng lượt cũng không được quyết định kết quả.
      mic.words('Hoàn thành', true);
      await tester.pumpAndSettle();
      expect(find.text('Đã xong bước'), findsNothing);
      expect(find.text('Nói'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('UF5 giữ kết quả cuối đến trong lúc dừng và hỏi về bước một lần',
      (tester) async {
    final mic = await startCheckIn(tester);
    mic.words('Tôi', false);
    mic.duringStop = () {
      mic.words('Tôi đã hoàn thành', true);
      mic.done();
      mic.words('Bỏ qua', true);
    };
    await tester.tap(find.text('Dừng'));
    await tester.pumpAndSettle();
    expect(find.text('Đã xong bước'), findsOneWidget);
    expect(find.text('Bỏ qua phiên'), findsNothing);
  });

  for (final event in ['error', 'done', 'final']) {
    testWidgets('Hỏi lịch không bật lại mic sau $event trong lúc mở',
        (tester) async {
      final mic = _Speech();
      mic.duringStart = () {
        switch (event) {
          case 'done':
            mic.done();
          case 'error':
            mic.fail('error_no_match');
          case 'final':
            mic.words('Chọn ngày nào', true);
        }
      };
      await tester.pumpWidget(MaterialApp(
        theme: MelbelTheme.themeFor(isDark: false),
        home: CalendarVoiceQuestionScreen(speech: mic),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Bắt đầu nói'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('Dừng nghe'), findsNothing);
      expect(find.byTooltip('Bắt đầu nói'), findsOneWidget);
      mic.words('Lời cũ đến trễ', true);
      await tester.pump();
      expect(find.text('Lời cũ đến trễ'), findsNothing);
    });
  }
}
