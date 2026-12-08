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

  /// Câu Melbel nói sau khi phân rã xong. Không trách móc khi thiếu giờ.
  static String build({
    required String? displayName,
    required String taskTitle,
    required int stepCount,
    String? firstStepTitle,
    DateTime? firstStart,
    DateTime? deadline,
    required bool feasible,
    int? deficitMinutes,
    DateTime? now,
  }) {
    final clock = now ?? DateTime.now();
    final name = callName(displayName);
    final greeting = name == null ? 'Chào bạn!' : 'Chào $name!';
    final title = taskTitle.trim().isEmpty ? 'việc này' : taskTitle.trim();
    final parts = <String>[greeting];

    if (stepCount <= 0) {
      parts.add('Mình đã xếp lịch cho $title.');
    } else {
      parts.add('Mình đã chia $title thành $stepCount bước.');
    }

    final firstTitle = firstStepTitle?.trim() ?? '';
    if (firstStart != null) {
      parts.add(firstTitle.isEmpty
          ? 'Bắt đầu lúc ${spokenMoment(firstStart, clock)}.'
          : 'Bắt đầu lúc ${spokenMoment(firstStart, clock)} với bước $firstTitle.');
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
}
