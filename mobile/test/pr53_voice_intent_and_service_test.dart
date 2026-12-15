import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/services/plan_voice_intent.dart';
import 'package:proplan_va/services/voice_service.dart';
import 'package:speech_to_text/speech_recognition_result.dart';
import 'package:speech_to_text/speech_to_text.dart';

const _realisticCorpus = <String, PlanVoiceIntent>{
  // Questions.
  'chốt hả bạn': PlanVoiceIntent.unclear,
  'chốt à bạn': PlanVoiceIntent.unclear,
  'có chốt được k': PlanVoiceIntent.unclear,
  'để sau có được không bạn': PlanVoiceIntent.unclear,
  'bao giờ chốt': PlanVoiceIntent.unclear,
  'làm sao chốt': PlanVoiceIntent.unclear,
  'sao lại chốt': PlanVoiceIntent.unclear,
  'khi nào chốt': PlanVoiceIntent.unclear,
  'chốt hay để sau': PlanVoiceIntent.unclear,
  'chốt bây giờ hay để sau': PlanVoiceIntent.unclear,
  'cho mình hỏi là có nên chốt': PlanVoiceIntent.unclear,
  'bạn ơi chốt được không': PlanVoiceIntent.unclear,
  'mình chốt được chưa bạn': PlanVoiceIntent.unclear,
  'chốt được à anh ơi': PlanVoiceIntent.unclear,
  'chốt hông bạn': PlanVoiceIntent.unclear,
  'để sau nhỉ': PlanVoiceIntent.unclear,
  'chốt theo phương án nào': PlanVoiceIntent.unclear,
  'chốt luôn hả cậu': PlanVoiceIntent.unclear,
  'có chốt được không mọi người': PlanVoiceIntent.unclear,
  'có chốt không em': PlanVoiceIntent.unclear,
  'bây giờ chốt hay chưa': PlanVoiceIntent.unclear,
  // Mixed.
  'xếp lịch đi mà đổi hạn sang thứ sáu': PlanVoiceIntent.adjust,
  'xếp lịch đi rồi sửa bước 2': PlanVoiceIntent.adjust,
  'ok nếu còn chỗ': PlanVoiceIntent.adjust,
  'để sau và sửa lại': PlanVoiceIntent.adjust,
  'ok tuy nhiên giờ chưa chắc': PlanVoiceIntent.adjust,
  'chốt miễn là có đủ giờ rảnh': PlanVoiceIntent.adjust,
  'chốt với điều kiện mình đồng ý': PlanVoiceIntent.adjust,
  'chốt với một điều kiện là mình đồng ý': PlanVoiceIntent.adjust,
  'chốt còn để mình cân nhắc': PlanVoiceIntent.unclear,
  'ừ để mình xem đã': PlanVoiceIntent.unclear,
  'ok nhưng coi lại giúp mình': PlanVoiceIntent.adjust,
  // Negations.
  'đừng vội chốt': PlanVoiceIntent.needsDetail,
  'không phải để sau': PlanVoiceIntent.needsDetail,
  'chớ chốt': PlanVoiceIntent.needsDetail,
  'đừng lúc khác': PlanVoiceIntent.needsDetail,
  'đừng xếp lịch đi': PlanVoiceIntent.needsDetail,
  'đừng có vội chốt': PlanVoiceIntent.needsDetail,
  'đừng có mà chốt': PlanVoiceIntent.needsDetail,
  'đừng có chốt vội': PlanVoiceIntent.needsDetail,
  'mình chưa sẵn sàng chốt': PlanVoiceIntent.needsDetail,
  'thôi thôi chốt gì': PlanVoiceIntent.needsDetail,
  'thôi khỏi chốt': PlanVoiceIntent.needsDetail,
  'chưa cần phải chốt': PlanVoiceIntent.needsDetail,
  'khỏi xếp lịch đi': PlanVoiceIntent.needsDetail,
  'đừng có để sau': PlanVoiceIntent.needsDetail,
  'đừng có chọn để sau': PlanVoiceIntent.needsDetail,
  'đừng cho mình chốt': PlanVoiceIntent.needsDetail,
  // Confirm.
  'đúng rồi, chốt đi': PlanVoiceIntent.confirm,
  'ok chốt': PlanVoiceIntent.confirm,
  'được rồi': PlanVoiceIntent.confirm,
  'chốt đi bạn ơi': PlanVoiceIntent.confirm,
  'xếp lịch đi': PlanVoiceIntent.confirm,
  'tạo phương án đi': PlanVoiceIntent.confirm,
  'chia việc đi': PlanVoiceIntent.confirm,
  'ok làm tiếp': PlanVoiceIntent.confirm,
  'chốt nha': PlanVoiceIntent.confirm,
  'chuẩn rồi chốt đi': PlanVoiceIntent.confirm,
  'dạ chốt ạ': PlanVoiceIntent.confirm,
  'chốt luôn đi': PlanVoiceIntent.confirm,
  'xếp lịch luôn đi': PlanVoiceIntent.confirm,
  // Later.
  'để sau đi': PlanVoiceIntent.later,
  'để sau bạn ơi': PlanVoiceIntent.later,
  'lát nữa nha': PlanVoiceIntent.later,
  'mai tính nhé': PlanVoiceIntent.later,
  'để mai nói tiếp': PlanVoiceIntent.later,
  'để sau nhé bạn': PlanVoiceIntent.later,
  'để tôi tính': PlanVoiceIntent.later,
  'lúc khác nha': PlanVoiceIntent.later,
  'ok lát nữa mình chốt': PlanVoiceIntent.later,
  // Adjust.
  'đổi hạn sang thứ sáu': PlanVoiceIntent.adjust,
  'sửa bước hai': PlanVoiceIntent.adjust,
  'sửa thành 25 phút': PlanVoiceIntent.adjust,
  'tách bước đọc đề': PlanVoiceIntent.adjust,
  'ok đổi bước hai': PlanVoiceIntent.adjust,
  'sửa hạn chót': PlanVoiceIntent.adjust,
  'thêm giờ rảnh': PlanVoiceIntent.adjust,
};

const _additionalCases = <String, PlanVoiceIntent>{
  'co chot duoc a': PlanVoiceIntent.unclear,
  'dung de sau': PlanVoiceIntent.needsDetail,
  'dung co lap tuc chot': PlanVoiceIntent.needsDetail,
  'dung roi chot di': PlanVoiceIntent.confirm,
  'chốt nhỉ': PlanVoiceIntent.unclear,
  'chốt đi ạ': PlanVoiceIntent.confirm,
  'vâng chốt ạ': PlanVoiceIntent.confirm,
  'xếp lịch hay để sau': PlanVoiceIntent.unclear,
  'hay là để sau': PlanVoiceIntent.unclear,
  'chốt hả ad': PlanVoiceIntent.unclear,
  'chốt nhỉ bro': PlanVoiceIntent.unclear,
  'chốt bằng cách nào': PlanVoiceIntent.unclear,
  'chốt từ bước nào': PlanVoiceIntent.unclear,
  'chốt bây giờ': PlanVoiceIntent.confirm,
  'chốt bây giờ hay đổi sang 8 giờ': PlanVoiceIntent.adjust,
  'đúng, chốt đi': PlanVoiceIntent.confirm,
  'đừng chốt đi': PlanVoiceIntent.needsDetail,
  'thôi chốt đi': PlanVoiceIntent.confirm,
  'thôi chốt nhé': PlanVoiceIntent.confirm,
  'thôi để sau đi': PlanVoiceIntent.later,
};

const _adversarialCorpus = <String, PlanVoiceIntent>{
  'dung roi chot di': PlanVoiceIntent.confirm,
  'dung chot': PlanVoiceIntent.needsDetail,
  'chot luon đi ạ': PlanVoiceIntent.confirm,
  'chot à': PlanVoiceIntent.unclear,
  'xếp lịch luôn đi': PlanVoiceIntent.confirm,
  'chốt luôn hả Melbel': PlanVoiceIntent.unclear,
  'để sau được hả Melbel': PlanVoiceIntent.unclear,
  'chốt trong trường hợp còn chỗ': PlanVoiceIntent.adjust,
  'giả sử còn chỗ thì chốt': PlanVoiceIntent.adjust,
  'đâu có đồng ý': PlanVoiceIntent.needsDetail,
  'chốt gì mà chốt': PlanVoiceIntent.needsDetail,
  'dung tu dong thuc hien viec chot': PlanVoiceIntent.needsDetail,
  'mình có chốt được': PlanVoiceIntent.unclear,
};

const _wholeUtteranceCases = <String, PlanVoiceIntent>{
  'chốt quyển vở': PlanVoiceIntent.unclear,
  'để sau bài hát': PlanVoiceIntent.unclear,
  'đồng ý táo xanh': PlanVoiceIntent.unclear,
  'tạo phương án robot': PlanVoiceIntent.unclear,
  'chốt 東京': PlanVoiceIntent.unclear,
  'chốt hở Melbel': PlanVoiceIntent.unclear,
  'chốt nhỉ Melbel': PlanVoiceIntent.unclear,
  'chốt ư Melbel': PlanVoiceIntent.unclear,
  'chot ha melbel': PlanVoiceIntent.unclear,
  'mình có chốt được rồi': PlanVoiceIntent.confirm,
  'dạ Melbel ơi chốt kế hoạch này giúp mình ạ': PlanVoiceIntent.confirm,
  'Melbel ơi để sau nhé bạn': PlanVoiceIntent.later,
};

const _draftAndDelegationCases = <String, PlanVoiceIntent>{
  'chốt nháp thôi': PlanVoiceIntent.unclear,
  'chốt tạm phương án này': PlanVoiceIntent.unclear,
  'để tôi chốt': PlanVoiceIntent.unclear,
  'để tôi tự chốt': PlanVoiceIntent.unclear,
  'chốt kế hoạch này giúp mình': PlanVoiceIntent.confirm,
  'xác nhận tạm kế hoạch này': PlanVoiceIntent.unclear,
  'xếp tạm phương án này': PlanVoiceIntent.unclear,
  'lưu nháp giúp mình': PlanVoiceIntent.later,
  'tạm lưu bản nháp': PlanVoiceIntent.later,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('PlanVoiceIntentParser realistic corpus', () {
    for (final entry in _realisticCorpus.entries) {
      test(entry.key, () {
        expect(PlanVoiceIntentParser.classify(entry.key), entry.value);
      });
    }
  });

  group('PlanVoiceIntentParser accent and context regressions', () {
    for (final entry in _additionalCases.entries) {
      test(entry.key, () {
        expect(PlanVoiceIntentParser.classify(entry.key), entry.value);
      });
    }
  });

  group('PlanVoiceIntentParser adversarial corpus', () {
    for (final entry in _adversarialCorpus.entries) {
      test(entry.key, () {
        expect(PlanVoiceIntentParser.classify(entry.key), entry.value);
      });
    }
  });

  group('PlanVoiceIntentParser whole utterance', () {
    for (final entry in _wholeUtteranceCases.entries) {
      test(entry.key, () {
        expect(PlanVoiceIntentParser.classify(entry.key), entry.value);
      });
    }
  });

  group('PlanVoiceIntentParser draft and delegation', () {
    for (final entry in _draftAndDelegationCases.entries) {
      test(entry.key, () {
        expect(PlanVoiceIntentParser.classify(entry.key), entry.value);
      });
    }
  });

  group('OnDeviceSpeechService startup', () {
    late _PendingSpeechToText speech;
    late OnDeviceSpeechService service;

    setUp(() {
      speech = _PendingSpeechToText();
      service = OnDeviceSpeechService(speech: speech);
    });
    tearDown(() => service.dispose());

    Future<bool> start({
      void Function(String, bool)? onWords,
      void Function(double)? onSoundLevel,
    }) =>
        service.start(
          onWords: onWords ?? ((_, __) => fail('Unexpected speech result')),
          onError: (message) => fail(message),
          onDone: () => fail('Unexpected completion'),
          onSoundLevel: onSoundLevel,
        );

    test('stop during initialization prevents listening', () async {
      final started = start();
      await service.stop();
      speech.initialized.complete(true);
      speech.localesReady.complete([LocaleName('vi_VN', 'Tiếng Việt')]);
      speech.listenReady.complete();

      expect(await started, isFalse);
      expect(speech.listenCalls, 0);
      expect(service.isListening, isFalse);
    });

    test('stop during locale lookup prevents listening', () async {
      final started = start();
      speech.initialized.complete(true);
      await speech.localesRequested.future;
      await service.stop();
      speech.localesReady.complete([LocaleName('vi_VN', 'Tiếng Việt')]);
      speech.listenReady.complete();

      expect(await started, isFalse);
      expect(speech.listenCalls, 0);
      expect(service.isListening, isFalse);
    });

    test('stop during listen closes a recognition session started late',
        () async {
      final started = start();
      speech.initialized.complete(true);
      speech.localesReady.complete([LocaleName('vi_VN', 'Tiếng Việt')]);
      await speech.listenRequested.future;
      await service.stop();
      speech.listenReady.complete();

      expect(await started, isFalse);
      expect(speech.listenCalls, 1);
      expect(speech.stopCalls, 2);
      expect(service.isListening, isFalse);
    });

    test('a restarted session ignores the old results and sound levels',
        () async {
      final oldWords = <String>[];
      final newWords = <String>[];
      final oldLevels = <double>[];
      final newLevels = <double>[];
      speech.initialized.complete(true);
      speech.localesReady.complete([LocaleName('vi_VN', 'Tiếng Việt')]);
      speech.listenReady.complete();

      expect(
        await start(
          onWords: (words, _) => oldWords.add(words),
          onSoundLevel: oldLevels.add,
        ),
        isTrue,
      );
      await service.stop();
      expect(
        await start(
          onWords: (words, _) => newWords.add(words),
          onSoundLevel: newLevels.add,
        ),
        isTrue,
      );

      speech.emitResult(0, 'chốt kế hoạch');
      speech.soundLevels[0]?.call(2);
      expect(service.hasRecognizedSpeech, isFalse);
      speech.emitResult(1, 'sửa bước hai');
      speech.soundLevels[1]?.call(7);

      expect(oldWords, isEmpty);
      expect(newWords, ['sửa bước hai']);
      expect(oldLevels, isEmpty);
      expect(newLevels, [7]);
    });

    test('old listen completion keeps the restarted native session active',
        () async {
      speech.initialized.complete(true);
      speech.localesReady.complete([LocaleName('vi_VN', 'Tiếng Việt')]);
      final old = start();
      await speech.listenRequested.future;
      await service.stop();
      expect(await start(), isTrue);
      expect(service.isListening, isTrue);

      speech.listenReady.complete();

      expect(await old, isFalse);
      expect(service.isListening, isTrue);
      expect(speech.stopCalls, 1);
    });
  });

  test('restart flushes the stopped native final before replacing its listener',
      () async {
    const channel = MethodChannel('plugin.csdcorp.com/speech_to_text');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final service =
        OnDeviceSpeechService(speech: SpeechToText.withMethodChannel());
    final platformCalls = <String>[];
    var awaitingStoppedFinal = false;

    Future<void> platformEvent(String method, String value) =>
        messenger.handlePlatformMessage(
          channel.name,
          channel.codec.encodeMethodCall(MethodCall(method, value)),
          null,
        );

    Future<void> platformFinal(String text) => platformEvent(
          'textRecognition',
          jsonEncode(SpeechRecognitionResult.init(
            [SpeechRecognitionWords(text, null, 1)],
            ResultType.finalResult,
          )),
        );

    messenger.setMockMethodCallHandler(channel, (call) async {
      platformCalls.add(call.method);
      switch (call.method) {
        case 'has_permission':
        case 'initialize':
          return true;
        case 'locales':
          return ['vi_VN:Tiếng Việt'];
        case 'listen':
          await platformEvent('notifyStatus', 'listening');
          return true;
        case 'stop':
          awaitingStoppedFinal = true;
          await platformEvent('notifyStatus', 'notListening');
          return null;
        case 'cancel':
          if (awaitingStoppedFinal) {
            awaitingStoppedFinal = false;
            await platformEvent('notifyStatus', 'doneNoResult');
          }
          return null;
      }
      fail('Unexpected speech method ${call.method}');
    });
    addTearDown(() async {
      await service.dispose();
      messenger.setMockMethodCallHandler(channel, null);
      channel.setMethodCallHandler(null);
    });

    Future<bool> start(List<String> words) => service.start(
          onWords: (value, _) => words.add(value),
          onError: fail,
          onDone: () => fail('Received completion before the active result'),
        );
    final firstWords = <String>[];
    final secondWords = <String>[];

    expect(await start(firstWords), isTrue);
    await service.stop();
    expect(awaitingStoppedFinal, isTrue);
    expect(await start(secondWords), isTrue);

    if (awaitingStoppedFinal) await platformFinal('chốt kế hoạch');
    await platformFinal('sửa bước hai');

    expect(firstWords, isEmpty);
    expect(secondWords, ['sửa bước hai']);
    expect(platformCalls.where((call) => call != 'locales'), [
      'has_permission',
      'initialize',
      'listen',
      'stop',
      'has_permission',
      'cancel',
      'listen',
    ]);
  });
}

class _PendingSpeechToText extends Fake implements SpeechToText {
  final initialized = Completer<bool>();
  final localesRequested = Completer<void>();
  final localesReady = Completer<List<LocaleName>>();
  final listenRequested = Completer<void>();
  final listenReady = Completer<void>();
  final results = <SpeechResultListener>[];
  final soundLevels = <SpeechSoundLevelChange?>[];

  int get listenCalls => results.length;
  int stopCalls = 0;

  @override
  bool isListening = false;

  @override
  Future<bool> initialize({
    SpeechErrorListener? onError,
    SpeechStatusListener? onStatus,
    debugLogging = false,
    Duration finalTimeout = SpeechToText.defaultFinalTimeout,
    List<SpeechConfigOption>? options,
  }) =>
      initialized.future;

  @override
  Future<List<LocaleName>> locales() {
    if (!localesRequested.isCompleted) localesRequested.complete();
    return localesReady.future;
  }

  @override
  Future<void> listen({
    SpeechResultListener? onResult,
    Duration? listenFor,
    Duration? pauseFor,
    String? localeId,
    SpeechSoundLevelChange? onSoundLevelChange,
    cancelOnError = false,
    partialResults = true,
    onDevice = false,
    ListenMode listenMode = ListenMode.confirmation,
    sampleRate = 0,
    SpeechListenOptions? listenOptions,
  }) async {
    results.add(onResult!);
    soundLevels.add(onSoundLevelChange);
    if (listenCalls == 1) {
      listenRequested.complete();
      await listenReady.future;
    }
    isListening = true;
  }

  void emitResult(int session, String transcript) {
    results[session](SpeechRecognitionResult.init(
      [SpeechRecognitionWords(transcript, null, 1)],
      ResultType.finalResult,
    ));
  }

  @override
  Future<void> stop() async {
    stopCalls++;
    isListening = false;
  }

  @override
  Future<void> cancel() async {
    isListening = false;
  }
}
