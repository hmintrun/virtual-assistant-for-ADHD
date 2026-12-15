import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/services/availability_start_hint.dart';

void main() {
  final now = DateTime(2026, 12, 13, 19);
  final deadline = DateTime(2026, 12, 14);
  test('TN-06 giữ 22h30 khi có cả thời lượng và hạn lúc nửa đêm', () {
    const input = 'Tôi muốn học lúc 22h30 khoảng 1 tiếng. Hạn 0h sáng mai.';
    expect(availabilityStartHint(input, now: now, deadline: deadline),
        DateTime(2026, 12, 13, 22, 30));
  });

  // Mỗi phút trong ngày với 3 cách ghi STT. Mốc chỉ được dùng trước hạn.
  for (final separator in [':', 'h', ' giờ ']) {
    test('TN-06 mọi mốc HH${separator}mm, qua tháng và năm', () {
      final reference = DateTime(2026, 12, 31, 23, 55);
      for (var i = 0; i < Duration.minutesPerDay; i++) {
        final target = DateTime(2027).add(Duration(minutes: i));
        final h = target.hour.toString().padLeft(2, '0');
        final m = target.minute.toString().padLeft(2, '0');
        final input = 'Ngày mai bắt đầu lúc $h$separator$m';
        expect(availabilityStartHint(input, now: reference), target,
            reason: input);
        expect(availabilityStartHint(input, now: reference, deadline: target),
            isNull,
            reason: input);
      }
    });
  }

  for (final input in [
    'Muốn học lúc 22h30 rồi bắt đầu lúc 23h00',
    'Tôi không muốn học lúc 22h30',
    'Deadline lúc 22h30',
    'Hạn nộp bài lúc 22:30',
    'Làm lúc 22h30 hoặc 23h',
    'Học lúc 22:99',
    'Học lúc 24h',
    'Tôi học lúc 22h90',
    'Tôi học lúc 22 giờ rưỡi',
    'Tôi muốn học lúc 2 giờ chiều',
    'Học lúc 3h',
    'Học lúc 18h',
    'Rảnh từ 21h đến 23h',
    'Tôi muốn học lúc 22:30?',
    'Tôi muốn học lúc 22h30 ngày 16/12',
    'Tôi học lúc 22h30 thứ hai',
    'Mình bắt đầu lúc 22h30, à nhầm 21h',
    'Tôi chỉ học 1 tiếng',
  ]) {
    test('Không suy ra một mốc từ "$input"', () {
      expect(
          availabilityStartHint(input, now: now, deadline: deadline), isNull);
    });
  }

  test('#206 availabilityStartHintFromQuestion trích xuất giờ neo từ backend',
      () {
    expect(
      availabilityStartHintFromQuestion(
        'Bạn rảnh từ 09:10 đến mấy giờ?',
        now: DateTime(2026, 12, 14, 9, 0),
      ),
      DateTime(2026, 12, 14, 9, 10),
    );
    expect(
      availabilityStartHintFromQuestion(
        'Bạn rảnh từ 00:05 ngày 19/11 đến mấy giờ?',
        now: DateTime(2026, 11, 18, 23, 55),
      ),
      DateTime(2026, 11, 19, 0, 5),
    );
    expect(
      availabilityStartHintFromQuestion(
        'Tối nay bạn rảnh từ mấy giờ đến mấy giờ?',
        now: DateTime(2026, 12, 14, 9, 0),
      ),
      isNull,
    );
    expect(
      availabilityStartHintFromQuestion(
        'Bạn rảnh từ 09:10 đến mấy giờ?',
        now: DateTime(2026, 12, 14, 9, 0),
        deadline: DateTime(2026, 12, 14, 9, 10),
      ),
      isNull,
    );
  });
}
