import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/core/theme.dart';
import 'package:proplan_va/providers/theme_provider.dart';
import 'package:proplan_va/screens/settings_screen.dart';
import 'package:proplan_va/screens/support_screens.dart';
import 'package:proplan_va/services/adaptation_api.dart';
import 'package:proplan_va/services/voice_playback_service.dart';
import 'package:proplan_va/services/voice_service.dart';

class _Mic extends OnDeviceSpeechService {
  @override
  Future<bool> start({
    required void Function(String, bool) onWords,
    required void Function(String) onError,
    required void Function() onDone,
    void Function(double)? onSoundLevel,
  }) async {
    onWords('Hôm nay mình có mấy phiên', true);
    onDone();
    return true;
  }
}

class _Voice extends Fake implements VoicePlaybackService {
  final spoken = <String>[];
  Completer<void>? playback;
  @override
  bool get isSpeaking => false;
  @override
  Future<void> stop() async {
    if (playback != null && !playback!.isCompleted) playback!.complete();
  }

  @override
  Future<void> dispose() async {}
  @override
  Future<VoicePlaybackResult> speakText(String text, {String? voice}) async {
    spoken.add(text);
    await playback?.future;
    return VoicePlaybackResult(VoicePlaybackSource.backend, text: text);
  }
}

final _now = DateTime(2026, 12, 14, 14, 35);

Map<String, dynamic> _slot(String id, String state, int delta,
    {int length = 40}) {
  final start = _now.add(Duration(minutes: delta));
  return {
    'session_id': id,
    'step_title': id,
    'status': state,
    'scheduled_start': start.toUtc().toIso8601String(),
    'scheduled_end':
        start.add(Duration(minutes: length)).toUtc().toIso8601String(),
  };
}

ApiClient _api(FutureOr<Object?> Function(RequestOptions) reply) {
  final dio = Dio()
    ..interceptors.add(InterceptorsWrapper(onRequest: (request, handler) async {
      final data = await reply(request);
      handler.resolve(Response(requestOptions: request, data: {'data': data}));
    }));
  return ApiClient(dio: dio, bindSession: false);
}

Future<void> _open(WidgetTester tester, Widget page) async {
  tester.view.physicalSize = const Size(470, 1100);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(ChangeNotifierProvider<ThemeProvider>(
    create: (_) => ThemeProvider(),
    child: MaterialApp(
      theme: MelbelTheme.currentTheme,
      home: Builder(
          builder: (context) => Scaffold(
                  body: TextButton(
                onPressed: () => Navigator.push(
                    context, MaterialPageRoute<void>(builder: (_) => page)),
                child: const Text('Open'),
              ))),
    ),
  ));
  await tester.tap(find.text('Open'));
  await tester.pumpAndSettle();
}

Widget _calendar(_Voice voice, ApiClient client) => CalendarVoiceQuestionScreen(
      client: client,
      now: () => _now,
      speech: _Mic(),
      voice: voice,
    );

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));
  testWidgets(
      'B5 C2 spoken answer counts only remaining slots, once, chronologically',
      (tester) async {
    final voice = _Voice();
    final client = _api((request) => {
          'items': [
            if (request.path == '/schedule') ...[
              _slot('later', 'scheduled', 45),
              _slot('later', 'scheduled', 45),
              _slot('old', 'incomplete', -5),
              _slot('replacement', 'scheduled', 0),
              _slot('invalid', 'scheduled', 35, length: -1),
              _slot('tomorrow', 'scheduled', 24 * 60),
              _slot('expired', 'scheduled', -40),
              _slot('third', 'scheduled', 100),
              _slot('fourth', 'scheduled', 150),
              for (final state in [
                'completed',
                'skipped',
                'cancelled',
                'in_progress'
              ])
                _slot(state, state, 10),
            ],
          ]
        });
    await _open(tester, _calendar(voice, client));
    await tester.tap(find.byIcon(Icons.mic_rounded));
    await tester.pumpAndSettle();
    expect(voice.spoken, ['Hôm nay bạn còn 4 phiên. replacement lúc 14:35.']);
    expect(find.text(voice.spoken.single), findsOneWidget);
    expect(find.text('old'), findsNothing);
    expect(find.text('later'), findsOneWidget);
  });

  testWidgets(
      'C2 delayed results do not speak over a different date or replay on build',
      (tester) async {
    final voice = _Voice();
    final lateData = Completer<Object?>();
    var calls = 0;
    final client = _api((_) => ++calls == 1 ? lateData.future : {'items': []});
    await _open(tester, _calendar(voice, client));
    await tester.tap(find.byIcon(Icons.mic_rounded));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 30));
    expect(calls, 1);
    await tester.tap(find.text('Ngày mai'));
    await tester.pump();
    lateData.complete({'items': []});
    await tester.pumpAndSettle();
    expect(find.text('Ngày mai bạn không có phiên nào.'), findsOneWidget);
    expect(voice.spoken, isEmpty);
    await tester.tap(find.text('Nghe Melbel đọc lịch'));
    await tester.pumpAndSettle();
    expect(voice.spoken, ['Ngày mai bạn không có phiên nào.']);
  });

  testWidgets(
      'C2 no sessions is also a spoken response, even with duplicate STT done',
      (tester) async {
    final voice = _Voice();
    await _open(tester, _calendar(voice, _api((_) => {'items': []})));
    await tester.tap(find.byIcon(Icons.mic_rounded));
    await tester.pumpAndSettle();
    expect(voice.spoken, ['Hôm nay bạn không còn phiên nào.']);
    expect(find.text(voice.spoken.single), findsOneWidget);
  });

  testWidgets('C2 navigating away before a schedule response cancels speech',
      (tester) async {
    final voice = _Voice();
    final lateData = Completer<Object?>();
    await _open(tester, _calendar(voice, _api((_) => lateData.future)));
    await tester.tap(find.byIcon(Icons.mic_rounded));
    await tester.pump();
    await tester.binding.handlePopRoute();
    await tester.pump();
    lateData.complete({'items': []});
    await tester.pumpAndSettle();
    expect(voice.spoken, isEmpty);
  });

  testWidgets(
      'C2 stop an answer, then ask by text without replaying the first answer',
      (tester) async {
    final voice = _Voice()..playback = Completer<void>();
    await _open(tester, _calendar(voice, _api((_) => {'items': []})));
    await tester.tap(find.byIcon(Icons.mic_rounded));
    await tester.pumpAndSettle();
    expect(voice.playback!.isCompleted, isFalse);
    await tester.tap(find.text('Dừng đọc'));
    await tester.pumpAndSettle();
    expect(voice.playback!.isCompleted, isTrue);
    await tester.enterText(find.byType(TextField), 'Ngày mai có mấy phiên?');
    await tester.pump();
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(voice.spoken, [
      'Hôm nay bạn không còn phiên nào.',
      'Ngày mai bạn không có phiên nào.'
    ]);
  });

  testWidgets('A5 Back then Save submits the current value and revision once',
      (tester) async {
    final requests = <Map>[];
    final client = _api((request) {
      if (request.path == '/settings/change-requests') {
        requests.add(request.data as Map);
        return {'application_state': 'pending_review'};
      }
      return request.path == '/preferences'
          ? {
              'revision': 3,
              'effective_revision': 3,
              'work_interval_seconds': requests.isEmpty ? 1500 : 1800,
              'rest_interval_seconds': 300,
              'reminder_offsets': [900, 600, 300],
              'buffer_multiplier': 1.2,
              'reminder_style': 'gentle',
            }
          : null;
    });
    await _open(
        tester, SettingsScreen(api: client, adaptation: AdaptationApi(client)));
    await tester.tap(find.byTooltip('Tăng Tập trung'));
    await tester.pumpAndSettle();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Lưu'));
    await tester.pumpAndSettle();
    expect(requests.single['expected_preferences_revision'], 3);
    expect(requests.single['changes']['preferences'],
        {'work_interval_seconds': 1800});
  });

  testWidgets(
      'A5 protect changes from Android and toolbar Back, discard only on intent',
      (tester) async {
    final client = _api((request) => request.path == '/preferences'
        ? {
            'revision': 3,
            'effective_revision': 3,
            'work_interval_seconds': 1500,
            'rest_interval_seconds': 300,
            'reminder_offsets': [900, 600, 300],
            'buffer_multiplier': 1.2,
            'reminder_style': 'gentle',
          }
        : null);
    await _open(
        tester, SettingsScreen(api: client, adaptation: AdaptationApi(client)));
    expect(find.text('Lưu cài đặt'), findsNothing);
    await tester.tap(find.byTooltip('Tăng Tập trung'));
    await tester.pumpAndSettle();
    expect(find.text('Lưu cài đặt').hitTestable(), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Bạn chưa lưu cài đặt'), findsOneWidget);
    await tester.tap(find.text('Tiếp tục chỉnh'));
    await tester.pumpAndSettle();
    expect(find.text('30 phút'), findsOneWidget);
    await tester.tap(find.byTooltip('Quay lại'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Bỏ thay đổi'));
    await tester.pumpAndSettle();
    expect(find.text('Open'), findsOneWidget);
  });
}
