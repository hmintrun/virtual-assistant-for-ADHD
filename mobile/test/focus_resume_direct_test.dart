import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/core/api_client.dart';
import 'package:proplan_va/models/focus_session_model.dart';
import 'package:proplan_va/providers/focus_provider.dart';
import 'package:proplan_va/repositories/local_run_repository.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('tắt màn hình / đổi app rồi mở lại → vẫn ở màn tập trung, không chèn '
      'màn "Đã khôi phục phiên"', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    SharedPreferences.setMockInitialValues({'focus_device_id': 'test-device'});
    final dio = Dio()
      ..interceptors.add(InterceptorsWrapper(onRequest: (request, handler) {
        final data = request.path == '/sessions/s1/start'
            ? {'run_id': 'run-1', 'device_id': 'test-device', 'run_revision': 1}
            : <String, dynamic>{};
        handler.resolve(Response(
            requestOptions: request, statusCode: 200, data: {'data': data}));
      }));
    final focus = FocusProvider(
        api: ApiClient(dio: dio), repository: InMemoryRunRepository());
    addTearDown(focus.dispose);
    final now = DateTime.now();
    await focus.startSession(FocusSessionInfo(
      sessionId: 's1',
      scheduleRevision: 1,
      taskTitle: 'Việc',
      stepTitle: 'Bước',
      scheduledStart: now,
      scheduledEnd: now.add(const Duration(minutes: 10)),
      workSeconds: 600,
      restSeconds: 0,
      microTaskText: 'Mở tài liệu',
      segments: const [],
    ));
    await focus.startRun();
    expect(focus.isActiveRun, isTrue);
    final before = focus.stage;

    focus.reportAppVisibility(foreground: false);
    await focus.handleAppResume();
    focus.reportAppVisibility(foreground: true);

    expect(focus.stage, before);
    expect(focus.stage, isNot(FocusStage.recovery));
  });
}
