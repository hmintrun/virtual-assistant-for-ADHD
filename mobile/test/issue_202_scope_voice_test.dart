import 'package:flutter_test/flutter_test.dart';
import 'package:proplan_va/services/plan_voice_intent.dart';

void main() {
  group('#202 · lấy đúng phạm vi từ câu sửa bằng giọng nói', () {
    const cases = {
      'phạm vi là 2 chương': '2 chương',
      'Phạm vi là hai chương': 'hai chương',
      'phạm vi 2 chương đầu': '2 chương đầu',
      'đổi phạm vi thành chương 1 và chương 2': 'chương 1 và chương 2',
      'Sửa phạm vi thành 3 bài tập': '3 bài tập',
      'chuyển phạm vi sang chương 4': 'chương 4',
      'phạm vi còn 2 chương thôi': '2 chương thôi',
      'đổi phạm vi thành 2 chương, hạn chót thứ sáu': '2 chương',
      'phạm vi: 10 trang': '10 trang',
    };
    cases.forEach((spoken, scope) {
      test('“$spoken” → “$scope”', () {
        expect(PlanVoiceIntentParser.scopeFrom(spoken), scope);
      });
    });

    test('câu không nói phạm vi thì không đoán', () {
      expect(PlanVoiceIntentParser.scopeFrom('làm 2 chương thôi'), isNull);
      expect(
        PlanVoiceIntentParser.scopeFrom('sửa giờ rảnh tối nay 7 giờ đến 9 giờ'),
        isNull,
      );
    });
  });
}
