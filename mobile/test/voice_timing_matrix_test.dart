import 'dart:convert';
import 'dart:math';
import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/services/voice_endpointing.dart';
import 'package:proplan_va/services/plan_voice_summary.dart';

void main() {
  final base = DateTime(2026, 12, 14, 19);
  DateTime at(int ms) => base.add(Duration(milliseconds: ms));

  for (final floor in [-65, -54, -45, -40, -38, -34, -32, -30, -28, -25]) {
    for (final interval in [80, 120, 200, 250, 400]) {
      test('TN-02 nền $floor dB, lấy mẫu mỗi $interval ms, 20 chuỗi', () {
        final rng = Random(177 + floor + interval);
        final tracker =
            SilenceEndpointTracker(noSpeechTimeout: kVoiceNoSpeechTimeout);
        for (var sequence = 0; sequence < 20; sequence++) {
          tracker.reset();
          final noise = floor.toDouble();
          final voice = max(-38.0, noise + 12);
          final pauseMs = 1200 + rng.nextInt(2500);
          expect(tracker.hasDetectedSpeech, isFalse);
          expect(tracker.onSample(noise, at(0)), isFalse);
          expect(tracker.onSample(voice, at(interval)), isFalse);
          expect(tracker.hasDetectedSpeech, isFalse);
          expect(tracker.onSample(voice, at(2 * interval)), isFalse);
          expect(tracker.hasDetectedSpeech, isTrue);
          // Người nói dừng giữa câu để nghĩ. Phần sau phải được thu đủ.
          final gap = 3 * interval;
          for (var t = gap; t < gap + pauseMs; t += interval) {
            expect(tracker.onSample(noise, at(t)), isFalse);
          }
          expect(tracker.onSample(voice, at(gap + pauseMs)), isFalse);
          final quiet = gap + pauseMs + interval;
          int? endpoint;
          for (var t = 0; t <= 5000; t += interval) {
            final fan = noise + rng.nextDouble() * 4 - 2;
            if (tracker.onSample(fan, at(quiet + t))) {
              endpoint = t;
              break;
            }
          }
          expect(endpoint, inInclusiveRange(4000, 4000 + interval - 1),
              reason: 'chuỗi $sequence, nghỉ giữa câu $pauseMs ms');
        }
      });
    }

    test('TN-02 không nhận tiếng quạt dao động 2 dB là lời nói, nền $floor',
        () {
      final tracker =
          SilenceEndpointTracker(noSpeechTimeout: kVoiceNoSpeechTimeout);
      for (var i = 0; i <= 35; i++) {
        final fan = floor.toDouble() + (i.isOdd ? 2 : 0);
        expect(tracker.onSample(fan, at(200 * i)), i == 35);
        expect(tracker.hasDetectedSpeech, isFalse);
      }
    });
  }

  for (final count in [1, 30, 75, 150, 240, 299, 300, 301, 450, 600, 1200]) {
    test('TN-06 TTS giữ giờ đã nghe và câu hỏi với độ dài $count', () {
      const prompt =
          'Bạn muốn bắt đầu lúc 22 giờ 30 hôm nay. Bạn rảnh đến mấy giờ?';
      for (final word in ['ô', '🐈', 'bài ', 'III. ', 'nhiệm vụ 2.1 ']) {
        final summary = PlanVoiceSummary.draftRecap(
          title: word * count,
          scope: 'Chương hai',
          deadline: DateTime(2026, 12, 15),
          reviewQuestions: const [prompt],
          now: base,
        );
        expect(summary.length, lessThanOrEqualTo(600));
        expect(utf8.decode(utf8.encode(summary)), summary);
        expect(summary, contains(prompt), reason: word);
        expect(summary, isNot(contains('Đã đủ thông tin')));
      }
    });
  }
}
