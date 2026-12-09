/// Lời Melbel tóm tắt phương án phân rã (UF2) — vừa hiện trong bong bóng chat
/// vừa đọc to bằng TTS. Hàm thuần: không gọi mạng, không tính lịch (giờ lấy
/// nguyên từ phiên Backend/`scheduler_engine` đã xếp).
class PlanVoiceSummary {
  const PlanVoiceSummary._();

  /// Tên gọi thân mật từ `display_name`: tiếng Việt gọi bằng chữ cuối
  /// ("Lê Quang Khải" → "Khải"). Tài khoản dev/không có tên → null (gọi "bạn").
  static String? callName(String? displayName) {
    var raw = displayName?.trim() ?? '';
    if (raw.isEmpty || raw == 'Tài khoản của bạn') return null;
    raw = raw.replaceAll(RegExp(r'\(.*?\)'), '').trim();
    if (raw.isEmpty ||
        RegExp(r'^(user|test|dev)\b', caseSensitive: false).hasMatch(raw)) {
      return null;
    }
    // Email → bỏ phần sau @, không đọc tên miền.
    if (raw.contains('@')) raw = raw.split('@').first;
    final word = raw.split(RegExp(r'\s+')).last;
    if (word.length < 2 || RegExp(r'\d').hasMatch(word)) return null;
    return word[0].toUpperCase() + word.substring(1);
  }

  /// Giờ đọc tự nhiên: 09:00 → "9 giờ", 09:36 → "9 giờ 36".
  static String spokenTime(DateTime time) {
    final local = time.toLocal();
    return local.minute == 0
        ? '${local.hour} giờ'
        : '${local.hour} giờ ${local.minute}';
  }

  /// "hôm nay" / "ngày mai" / "thứ … ngày d/m" theo [now].
  static String spokenDay(DateTime time, DateTime now) {
    final local = time.toLocal();
    final day = DateTime(local.year, local.month, local.day);
    final today = DateTime(now.year, now.month, now.day);
    final diff = day.difference(today).inDays;
    if (diff == 0) return 'hôm nay';
    if (diff == 1) return 'ngày mai';
    return 'ngày ${local.day} tháng ${local.month}';
  }

  static String spokenMoment(DateTime time, DateTime now) =>
      '${spokenTime(time)} ${spokenDay(time, now)}';

  static const _ordinals = [
    'một',
    'hai',
    'ba',
    'bốn',
    'năm',
    'sáu',
    'bảy',
    'tám',
    'chín',
    'mười'
  ];

  /// Đọc tối đa 4 bước; nhiều hơn → 3 bước đầu + "và N bước nữa" cho câu khỏi dài.
  static const int maxSpokenSteps = 4;

  /// Câu Melbel nói sau khi phân rã xong: chào, đọc từng bước kèm giờ, rồi hỏi
  /// ý kiến. Không trách móc khi thiếu giờ.
  static String build({
    required String? displayName,
    required String taskTitle,
    List<({String title, DateTime? start})> steps = const [],
    DateTime? deadline,
    required bool feasible,
    int? deficitMinutes,
    DateTime? now,
  }) {
    final clock = now ?? DateTime.now();
    final name = callName(displayName);
    final title = taskTitle.trim().isEmpty ? 'việc này' : taskTitle.trim();
    final parts = <String>[name == null ? 'Chào bạn!' : 'Chào $name!'];

    if (steps.isEmpty) {
      parts.add('Mình đã xếp lịch cho $title rồi nè.');
    } else {
      parts.add('Mình đã chia $title thành ${steps.length} bước nè.');
      final spoken = steps.length > maxSpokenSteps
          ? steps.take(maxSpokenSteps - 1).toList()
          : steps;
      for (var i = 0; i < spoken.length; i++) {
        final step = spoken[i];
        final label = i < _ordinals.length ? _ordinals[i] : '${i + 1}';
        final stepTitle =
            step.title.trim().isEmpty ? 'bước chưa có tên' : step.title.trim();
        final start = step.start;
        parts.add(start == null
            ? 'Bước $label, $stepTitle.'
            : 'Bước $label, $stepTitle, lúc ${_spokenStepTime(start, clock, first: i == 0)}.');
      }
      if (steps.length > spoken.length) {
        parts.add('Và ${steps.length - spoken.length} bước nữa ở bên dưới.');
      }
    }

    if (feasible) {
      if (deadline != null) {
        parts.add('Vẫn kịp trước ${spokenMoment(deadline, clock)}.');
      }
      parts.add('Bạn thấy ổn không?');
    } else {
      final deficit = deficitMinutes ?? 0;
      parts.add(deficit > 0
          ? 'Còn thiếu khoảng $deficit phút trước hạn, mình nới hạn hoặc thêm giờ rảnh nhé?'
          : 'Mình chưa chắc lịch này vừa trước hạn, mình cùng kiểm tra lại nhé?');
    }
    return parts.join(' ');
  }

  /// Câu không bao giờ đổi → Backend/app cache được, không tốn thêm lượt Gemini.
  static const String unclearPrompt =
      'Mình chưa nghe rõ, bạn chạm mic nói lại nhé.';
  static const String needsDetailPrompt =
      'Bạn muốn sửa chỗ nào? Ví dụ, dời bước hai sang tối mai.';
  static const String confirmingPrompt = 'Ok, mình chốt kế hoạch nhé.';
  static const String confirmUndonePrompt =
      'Ok, mình chưa chốt. Bạn muốn sửa gì cứ nói nhé.';
  static const String adjustFailedPrompt =
      'Mình chưa sửa được theo ý này. Bạn nói cách khác, hoặc chạm bút chì để sửa bước nhé.';
  static const String cannotConfirmPrompt =
      'Lịch này chưa chốt được. Bạn chạm nút ở dưới để nới hạn hoặc thêm giờ rảnh nhé.';

  /// Lời Melbel sau khi sửa bằng giọng: CHỈ đọc phần thay đổi, không đọc lại
  /// cả kế hoạch. [before]/[after] theo thứ tự bước hiện trên màn.
  static String changes({
    required List<({String key, String title, DateTime? start, int minutes})>
        before,
    required List<({String key, String title, DateTime? start, int minutes})>
        after,
    required bool feasible,
    int? deficitMinutes,
    DateTime? now,
  }) {
    final clock = now ?? DateTime.now();
    final old = {for (final step in before) step.key: step};
    final changed = <String>[];
    for (var i = 0; i < after.length; i++) {
      final step = after[i];
      final label = i < _ordinals.length ? _ordinals[i] : '${i + 1}';
      final title =
          step.title.trim().isEmpty ? 'bước chưa có tên' : step.title.trim();
      final at = step.start == null
          ? ''
          : ', lúc ${spokenMoment(step.start!, clock)}';
      final previous = old[step.key];
      if (previous == null) {
        changed.add('Thêm bước $label, $title$at.');
        continue;
      }
      final moved = previous.start != step.start;
      final resized = previous.minutes != step.minutes && step.minutes > 0;
      final renamed = previous.title.trim() != step.title.trim();
      if (!moved && !resized && !renamed) continue;
      final detail = StringBuffer('Bước $label, $title');
      if (resized) detail.write(', làm ${step.minutes} phút');
      if (moved) detail.write(at);
      detail.write('.');
      changed.add(detail.toString());
    }
    final removed =
        before.where((s) => !after.any((n) => n.key == s.key)).length;
    if (changed.isEmpty && removed == 0) {
      return 'Mình chưa thấy kế hoạch thay đổi. $needsDetailPrompt';
    }
    final parts = <String>['Mình sửa xong rồi nè.'];
    if (removed > 0) parts.add('Đã bỏ $removed bước.');
    if (before.length != after.length) {
      parts.add('Giờ kế hoạch có ${after.length} bước.');
    }
    const maxSpoken = 3;
    parts.addAll(changed.take(maxSpoken));
    if (changed.length > maxSpoken) {
      parts.add('Và ${changed.length - maxSpoken} chỗ khác ở bên dưới.');
    }
    if (feasible) {
      parts.add('Bạn thấy ổn không?');
    } else {
      final deficit = deficitMinutes ?? 0;
      parts.add(deficit > 0
          ? 'Còn thiếu khoảng $deficit phút trước hạn, mình nới hạn hoặc thêm giờ rảnh nhé?'
          : 'Mình chưa chắc lịch này vừa trước hạn, mình cùng kiểm tra lại nhé?');
    }
    return parts.join(' ');
  }

  /// Bước đầu đọc kèm ngày; các bước sau chỉ thêm ngày khi khác ngày bước đầu.
  static String _spokenStepTime(DateTime start, DateTime now,
      {required bool first}) {
    if (first) return spokenMoment(start, now);
    final day = spokenDay(start, now);
    return day == 'hôm nay' ? spokenTime(start) : '${spokenTime(start)} $day';
  }
}
