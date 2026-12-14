import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/models/focus_session_model.dart';
import 'package:proplan_va/providers/focus_provider.dart';
import 'package:proplan_va/repositories/local_run_repository.dart';
import 'package:proplan_va/screens/focus_review_screens.dart';
import 'package:proplan_va/screens/focus_screen.dart';
import 'package:proplan_va/services/voice_playback_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _QuietAudioSink implements VoiceAudioSink {
  @override
  Future<void> playBytes(Uint8List bytes, {String? mimeType}) async {}

  @override
  Future<void> stop() async {}
}

class _QuietDeviceSpeaker implements DeviceSpeaker {
  @override
  Future<bool> speak(String text) async => false;

  @override
  Future<void> stop() async {}
}

class _SilentVoicePlaybackService extends VoicePlaybackService {
  _SilentVoicePlaybackService(ApiClient api)
      : super(
          api: api,
          audioSink: _QuietAudioSink(),
          deviceSpeaker: _QuietDeviceSpeaker(),
          cache: MemoryTtsAudioCache(),
        );

  @override
  bool get isSpeaking => false;

  @override
  Future<CheckInPromptPlayback> speakCheckInPrompt({
    required String fallbackText,
    String kind = 'final',
    bool isFinalSessionOfStep = false,
    String? expectedOutput,
    String? sessionOutcome,
    String? voice,
  }) async =>
      CheckInPromptPlayback(
        prompt: const {},
        playback: VoicePlaybackResult(
          VoicePlaybackSource.textOnly,
          text: fallbackText,
        ),
      );

  @override
  Future<void> stop() async {}
}

FocusSessionInfo _sessionWithWorkSeconds(int workSeconds) {
  final start = DateTime(2026, 12, 13, 1, 0);
  return FocusSessionInfo(
    sessionId: 'sess-162-$workSeconds',
    taskTitle: 'Đọc hai trang tài liệu thử nghiệm',
    stepTitle: 'Đọc hai trang tài liệu thử nghiệm',
    scheduledStart: start,
    scheduledEnd: start.add(Duration(seconds: workSeconds)),
    workSeconds: workSeconds,
    restSeconds: 0,
    microTaskText: '',
    segments: const [],
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('formatFocusDuration (#162)', () {
    test('formats sub-minute, exact-minute, and mixed durations accurately', () {
      expect(formatFocusDuration(-5), '0 phút');
      expect(formatFocusDuration(0), '0 phút');
      expect(formatFocusDuration(59), '59 giây');
      expect(formatFocusDuration(60), '1 phút');
      expect(formatFocusDuration(61), '1 phút 1 giây');
      expect(formatFocusDuration(72), '1 phút 12 giây');
      expect(formatFocusDuration(119), '1 phút 59 giây');
      expect(formatFocusDuration(120), '2 phút');
      expect(formatFocusDuration(1500), '25 phút');
    });
  });

  group('ReviewSessionCard planned vs actual consistency (#162)', () {
    const boundaries = <int, String>{
      59: '59 giây',
      60: '1 phút',
      61: '1 phút 1 giây',
      72: '1 phút 12 giây',
      119: '1 phút 59 giây',
      120: '2 phút',
    };

    for (final entry in boundaries.entries) {
      testWidgets('equal planned and actual ${entry.key}s show identical labels',
          (tester) async {
        await tester.pumpWidget(
          MaterialApp(
            theme: MelbelTheme.themeFor(isDark: false),
            home: Scaffold(
              body: ReviewSessionCard(
                session: _sessionWithWorkSeconds(entry.key),
                actualSeconds: entry.key,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.text('Kế hoạch: ${entry.value} · Thực tế: ${entry.value}'),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('different planned and actual durations format each side accurately',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: MelbelTheme.themeFor(isDark: true),
          home: Scaffold(
            body: ReviewSessionCard(
              session: _sessionWithWorkSeconds(1500),
              actualSeconds: 72,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.text('Kế hoạch: 25 phút · Thực tế: 1 phút 12 giây'),
        findsOneWidget,
      );
    });
  });

  testWidgets(
      'Check-in keeps exact 72s across restore, sheet cancel, and updates cleanly after correction',
      (tester) async {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(390, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final recordedCorrections = <Map<String, dynamic>>[];
    final dio = Dio(BaseOptions(baseUrl: 'http://backend.test/api/v1'));
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) {
          if (options.path == '/runs/run-162/actual-corrections') {
            final body = Map<String, dynamic>.from(options.data as Map);
            recordedCorrections.add(body);
            handler.resolve(
              Response(
                requestOptions: options,
                statusCode: 200,
                data: {
                  'data': {
                    'run_revision': 2,
                    'actual_work_seconds': body['self_report_work_seconds'],
                  },
                },
              ),
            );
            return;
          }
          handler.resolve(
            Response(
              requestOptions: options,
              statusCode: 200,
              data: const {'data': <String, dynamic>{}},
            ),
          );
        },
      ),
    );

    final api = ApiClient(dio: dio, bindSession: false);
    final repo = InMemoryRunRepository();
    final now = DateTime.now().toUtc();
    await repo.saveActiveRun({
      'stage': 'ended',
      'session': {
        'session_id': 'sess-162-72',
        'task_title': 'Đọc hai trang tài liệu thử nghiệm',
        'step_title': 'Đọc hai trang tài liệu thử nghiệm',
        'scheduled_start': now.subtract(const Duration(seconds: 72)).toIso8601String(),
        'scheduled_end': now.toIso8601String(),
        'work_seconds': 72,
        'rest_seconds': 0,
      },
      'server_run': {
        'run_id': 'run-162',
        'device_id': 'dev-162',
        'run_revision': 1,
        'check_in': {
          'checkin_id': 'ci-162',
          'response_revision': 0,
          'response_state': 'open',
        },
      },
      'actual_work_seconds': 72,
      'run_ends_at': now.toIso8601String(),
    });

    FocusProvider buildProvider() => FocusProvider(
          api: api,
          ownerId: 'user-162',
          repository: repo,
          voicePlayback: _SilentVoicePlaybackService(api),
        );

    final first = buildProvider();
    addTearDown(first.dispose);
    await tester.runAsync(() => first.restore());

    await tester.pumpWidget(
      ChangeNotifierProvider<FocusProvider>.value(
        value: first,
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: const FocusScreen(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.text('Kế hoạch: 1 phút 12 giây · Thực tế: 1 phút 12 giây'),
      findsOneWidget,
    );

    // Open correction sheet -> verifies exact recorded 1 phút 12 giây is shown, then cancel.
    await tester.tap(find.byKey(const ValueKey('checkin-more-menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Sửa giờ'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Đã ghi nhận: 1 phút 12 giây.'), findsOneWidget);

    await tester.tap(find.text('Hủy'));
    await tester.pumpAndSettle();
    expect(first.actualWorkSeconds, 72);
    expect(
      find.text('Kế hoạch: 1 phút 12 giây · Thực tế: 1 phút 12 giây'),
      findsOneWidget,
    );

    // Re-open FocusScreen using a freshly restored FocusProvider -> raw 72s preserved.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    final reopened = buildProvider();
    addTearDown(reopened.dispose);
    await tester.runAsync(() => reopened.restore());
    expect(reopened.actualWorkSeconds, 72);

    await tester.pumpWidget(
      ChangeNotifierProvider<FocusProvider>.value(
        value: reopened,
        child: MaterialApp(
          theme: MelbelTheme.themeFor(isDark: false),
          home: const FocusScreen(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.text('Kế hoạch: 1 phút 12 giây · Thực tế: 1 phút 12 giây'),
      findsOneWidget,
    );

    // Adjust to 2 minutes via sheet -> sends 120s correction and updates check-in card.
    await tester.tap(find.byKey(const ValueKey('checkin-more-menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Sửa giờ'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, '2');
    await tester.tap(find.text('Làm thêm giờ'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Lưu điều chỉnh'));
    await tester.tap(find.text('Lưu điều chỉnh'));
    await tester.pumpAndSettle();

    expect(recordedCorrections, hasLength(1));
    expect(recordedCorrections.single['self_report_work_seconds'], 120);
    expect(reopened.actualWorkSeconds, 120);
    expect(
      find.text('Kế hoạch: 1 phút 12 giây · Thực tế: 2 phút'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });
}
