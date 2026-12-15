import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/screens/focus_screen.dart'
    show parseCheckInVoiceOutcome;
import 'package:proplan_va/services/plan_voice_intent.dart';
import 'package:proplan_va/services/plan_voice_summary.dart';

void main() {
  group('UF1–2 · lệnh chỉnh sửa tiếng Việt', () {
    for (final command in [
      'chốt đi',
      'xác nhận',
      'tạo phương án',
      'xếp lịch đi',
      'để sau',
      'lưu nháp',
    ]) {
      for (final sentence in [
        '$command？',
        '$command?!',
        'chuẩn bị $command',
        'khoan $command',
        'đừng $command',
        'mình đang hỏi có nên $command',
        '$command được hông',
      ]) {
        test('không chốt hoặc thoát từ “$sentence”', () {
          expect(PlanVoiceIntentParser.classify(sentence),
              isNot(anyOf(PlanVoiceIntent.confirm, PlanVoiceIntent.later)));
        });
      }
    }
    for (final sentence in [
      'chót',
      'dược',
      'gọi là chốt',
      'tốt nghiệp chốt',
      'chốt đi. Lưu nháp đi.',
      'để sau. Chốt ngay.',
      'chốt luôn, à thôi',
      'cho mình xem, chốt à',
    ]) {
      test('không tự quyết “$sentence”', () {
        expect(PlanVoiceIntentParser.classify(sentence),
            isNot(anyOf(PlanVoiceIntent.confirm, PlanVoiceIntent.later)));
      });
    }
    for (final action in ['xóa bước một', 'đổi hạn', 'gộp lại', 'đổi giờ']) {
      for (final prefix in ['đừng', 'khoan', 'chớ', 'không được']) {
        test('không gửi lệnh phủ định “$prefix $action”', () {
          expect(PlanVoiceIntentParser.classify('$prefix $action'),
              PlanVoiceIntent.needsDetail);
        });
      }
    }
    for (final entry in {
      'CHỐT ĐI!': PlanVoiceIntent.confirm,
      'Chốt được rồi ạ.': PlanVoiceIntent.confirm,
      'Chốt giúp mình với': PlanVoiceIntent.confirm,
      'Để mai nói tiếp.': PlanVoiceIntent.later,
      'Ok lát nữa mình chốt': PlanVoiceIntent.later,
      'Lưu bản nháp giúp mình.': PlanVoiceIntent.later,
      'Đổi giờ rảnh thành 22h30 đến 23h': PlanVoiceIntent.adjust,
      'Đừng xóa bước một, chỉ đổi tên bước hai': PlanVoiceIntent.adjust,
      'Không phải 30 phút, sửa còn 15 phút': PlanVoiceIntent.adjust,
      'Không được, đổi hạn sang sáng mai': PlanVoiceIntent.adjust,
      'Không được đổi hạn sang sáng mai': PlanVoiceIntent.needsDetail,
      'Đổi hạn chót sang 19 giờ': PlanVoiceIntent.adjust,
      'Sửa bước một xuống còn mười lăm phút': PlanVoiceIntent.adjust,
      'Giữ phạm vi nhưng tăng thêm 5 phút': PlanVoiceIntent.adjust,
    }.entries) {
      test('giữ ý định “${entry.key}”', () {
        expect(PlanVoiceIntentParser.classify(entry.key), entry.value);
      });
    }
  });
  group('UF5 · không trả lời thay người dùng', () {
    for (final outcome in [
      'hoàn thành',
      'xong rồi',
      'bỏ qua',
      'chưa xong',
      'bận rồi',
    ]) {
      for (final sentence in [
        '$outcome hông',
        '$outcome đúng không',
        '$outcome được ko',
        '$outcome hả',
        'khum $outcome',
        'hông $outcome',
        'chọn $outcome ở đâu',
        'tôi nghe nói $outcome',
        'Melbel vừa nói $outcome',
        'đọc lại $outcome',
        'hãy nói $outcome',
        'bạn chọn $outcome',
        'cứ coi như $outcome',
        'có vẻ $outcome',
        '$outcome, à tôi nói nhầm',
        '$outcome... khoan',
        'hình như $outcome',
        '$outcome？',
        '$outcome phải hông',
        'đâu phải $outcome',
      ]) {
        test('không chấp nhận “$sentence”', () {
          expect(parseCheckInVoiceOutcome(sentence), isNull);
        });
      }
    }
    for (final sentence in [
      'hoàn thành được hai chương trên năm chương',
      'hoàn thành 2 trang trong tổng cộng 6 trang',
      'tôi đã xong 2 trên tổng 5 phần',
      'hoàn thành 3 trong tổng số 4 câu',
      'hoàn thành ¾ bài tập',
      'đã xong ½ bài',
      'hoàn thành 2∕5 câu',
      'Tôi đã hoàn thành được một chút',
      'Tôi đã hoàn thành một số mục',
      'Tôi đã hoàn thành phần lớn',
      'Tôi hoàn thành rồi còn 2 bài',
      'Tôi đã hoàn thành hầu hết công việc',
      'Tôi làm xong rồi còn ba bước',
      'chưa xong rồi xong rồi',
      'Xong, có việc đột xuất',
      'xong, bỏ qua',
      'xong rồi, chưa hoàn thành',
      'bỏ qua, tôi chỉ nói thử',
      'mình chưa biết đã hoàn thành',
      'tí nữa hoàn thành',
      'nếu hoàn thành rồi',
      'mình phải hoàn thành',
      'cần hoàn thành',
      'mong hoàn thành',
      'mục tiêu là hoàn thành',
      'để hoàn thành báo cáo',
    ]) {
      test('chưa đủ căn cứ “$sentence”', () {
        expect(parseCheckInVoiceOutcome(sentence), isNull);
      });
    }
    for (final entry in {
      'Tôi nấu cơm xong rồi': 'completed',
      'Tôi chọn hoàn thành': 'completed',
      'Mình đã hoàn thành 100 %': 'completed',
      'Đã xong bài 3': 'completed',
      'Mình đã hoàn thành đúng giờ.': 'completed',
      'Tôi chưa làm xong phần hai': 'incomplete',
      'Mình chưa kịp làm xong': 'incomplete',
      'Tôi chưa làm xong đâu': 'incomplete',
      'Mình có việc đột xuất': 'busy',
      'Mình phải đi, có việc đột xuất': 'busy',
      'Mình đang bận': 'busy',
      'Bỏ qua phiên này': 'skipped',
      'Hoãn phiên này': 'skipped',
    }.entries) {
      test('giữ câu rõ ràng “${entry.key}”', () {
        expect(parseCheckInVoiceOutcome(entry.key), entry.value);
      });
    }
  });

  group('TTS · chỉ đọc điều đã biết', () {
    final now = DateTime(2026, 12, 14, 21);
    for (final hint in [
      'Bạn rảnh từ 22h30 đến mấy giờ?',
      'Giờ rảnh bắt đầu lúc 22:30, bạn làm đến khi nào?',
      'Bạn rảnh từ 22 giờ 30 đến mấy giờ?',
      'Bạn rảnh từ mười giờ tối đến mấy giờ?',
      'Bạn muốn bắt đầu lúc 22 giờ 30 hôm nay. Bạn rảnh đến mấy giờ?',
    ]) {
      test('TN-06 · giữ mốc đã nghe trong “$hint”', () {
        final spoken = PlanVoiceSummary.draftRecap(
          title: 'Học bài',
          scope: 'Một chương',
          deadline: DateTime(2026, 12, 15),
          reviewQuestions: [hint, hint, 'Bạn rảnh vào khung giờ nào?'],
          now: now,
        );
        expect(hint.allMatches(spoken), hasLength(1));
        expect(spoken, isNot(contains('Bạn rảnh vào khung giờ nào?')));
        expect(spoken, isNot(contains('23 giờ 30')));
      });
    }
    test('không khẳng định đã có đủ giờ khi mới đủ dữ liệu', () {
      final spoken = PlanVoiceSummary.draftRecap(
        title: 'Học bài',
        scope: 'Một chương',
        deadline: DateTime(2026, 12, 15),
        hasAvailability: true,
        now: now,
      );
      expect(spoken, contains('đủ thông tin'));
      expect(spoken, contains('Tạo phương án'));
    });
    test('việc trống chưa thể tạo phương án dù ba trường khác đủ', () {
      final spoken = PlanVoiceSummary.draftRecap(
        title: '  ',
        scope: 'Một chương',
        deadline: DateTime(2026, 12, 15),
        hasAvailability: true,
        now: now,
      );
      expect(spoken, contains('thiếu tên công việc'));
      expect(spoken, isNot(contains('Tạo phương án')));
    });
    test('không nói đã xếp lịch khi chưa có bước và thiếu thời gian', () {
      final spoken = PlanVoiceSummary.build(
        displayName: null,
        taskTitle: 'Đọc sách',
        feasible: false,
        deficitMinutes: 8,
        now: now,
      );
      expect(spoken, isNot(contains('đã xếp lịch')));
      expect(spoken, contains('thiếu khoảng 8 phút'));
    });
    test('khi lời đọc quá dài, giữ ưu tiên mốc hạn và giờ rảnh', () {
      final spoken = PlanVoiceSummary.draftRecap(
        title: 'Học bài',
        scope: 'Mục tiêu ôn tập ' * 30,
        deadline: DateTime(2026, 12, 15),
        slots: [
          (start: DateTime(2026, 12, 14, 22, 30), end: DateTime(2026, 12, 15))
        ],
        now: now,
      );
      expect(spoken.length, lessThanOrEqualTo(580));
      expect(spoken, contains('Hạn chót 0 giờ ngày mai'));
      expect(spoken, contains('Giờ rảnh 22 giờ 30 hôm nay đến 0 giờ ngày mai'));
    });
  });
}
