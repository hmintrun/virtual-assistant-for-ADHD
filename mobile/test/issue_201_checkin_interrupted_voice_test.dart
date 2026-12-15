import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/screens/focus_screen.dart';

void main() {
  group('#201 · câu kể việc đột xuất tự nhiên được nhận là Đột xuất', () {
    for (final words in [
      'Mình có việc đột xuất phải đi, chưa làm xong',
      'Mình có việc đột xuất phải đi chưa làm xong',
      'Có việc đột xuất nên chưa xong',
      'Tôi bận đột xuất, chưa làm xong',
      'Đột xuất, chưa xong.',
      'Có việc đột xuất',
      'Mình có việc gấp',
      'Mình phải đi gấp',
      'Em phải đi ngay',
      'Có việc gấp nên phải dừng',
      'Có chuyện đột xuất rồi, phải đi liền',
      'Tui bị việc gấp phải về, chưa có làm xong nha',
    ]) {
      test('“$words”', () {
        expect(parseCheckInVoiceOutcome(words), 'busy');
      });
    }
  });

  group('#201 · câu nước đôi hoặc câu hỏi vẫn hỏi lại', () {
    for (final words in [
      'Mình xong rồi, có việc đột xuất',
      'Mình làm được một nửa, có việc đột xuất',
      'Có việc đột xuất không',
      'Nếu có việc đột xuất thì sao',
      'Có việc đột xuất chưa',
      'Có việc đột xuất hay bỏ qua',
      'Mình phải đi',
      'Đột xuất?',
      'Bạn nói có việc đột xuất',
    ]) {
      test('“$words”', () {
        expect(parseCheckInVoiceOutcome(words), isNull);
      });
    }
  });

  test('#201 · không hiểu thì Melbel hỏi lại bằng giọng nói', () {
    final source = File('lib/screens/focus_screen.dart').readAsStringSync();
    expect(source, contains('speakText(checkInVoiceRetryPrompt)'));
    expect(checkInVoiceRetryPrompt, contains('đột xuất'));
  });
}
