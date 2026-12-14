/// TN-06 / #206. Mốc bắt đầu nghe được chỉ để gợi ý khi chưa có khung giờ.
/// Không suy ra giờ kết thúc từ thời lượng công việc, không ghi vào draft.
DateTime? availabilityStartHintFromQuestion(
  String question, {
  required DateTime now,
  DateTime? deadline,
}) {
  final cleaned = question.trim();
  if (cleaned.isEmpty) return null;
  final match = RegExp(
    r'rảnh\s+từ\s+([01]?\d|2[0-3]):([0-5]\d)(?:\s+ngày\s+(\d{1,2})/(\d{1,2}))?\s+đến\s+mấy\s+giờ',
    caseSensitive: false,
  ).firstMatch(cleaned);
  if (match == null) return null;
  final hour = int.parse(match[1]!);
  final minute = int.parse(match[2]!);
  final local = now.toLocal();
  var year = local.year;
  var month = local.month;
  var day = local.day;
  if (match[3] != null && match[4] != null) {
    day = int.parse(match[3]!);
    month = int.parse(match[4]!);
    if (month < 1 || month > 12 || day < 1 || day > 31) return null;
    if (month < local.month &&
        DateTime(year, month, day, hour, minute).isBefore(local)) {
      year += 1;
    }
  }
  final start = DateTime(year, month, day, hour, minute);
  if (start.month != month || start.day != day) return null;
  if (deadline != null && !start.isBefore(deadline)) return null;
  return start;
}

DateTime? availabilityStartHint(
  String input, {
  required DateTime now,
  DateTime? deadline,
}) {
  final text = input.toLowerCase().replaceAll(RegExp(r'\s+'), ' ').trim();
  // Không quyết định thay người dùng khi có phủ định, ngày cụ thể, nhiều
  // lựa chọn, giờ tương đối hoặc câu tự sửa.
  if (text.isEmpty ||
      RegExp(r'[?？]|\d/\d|(?:^|[ ,])(?:không|đừng|chưa|nhầm|à|hoặc|hay|thay vì|thứ|chủ nhật|ngày \d|hôm qua|ngày kia|ngày mốt)(?=[ ,.?!]|$)')
          .hasMatch(text)) {
    return null;
  }
  final starts = RegExp(
    r'(?:^|[ ,])(?:bắt đầu(?: làm| học)?(?: vào| từ)?(?: lúc)?|rảnh(?: từ| lúc)|(?:học|làm|ôn bài) (?:từ|lúc)) '
    r'(\d{1,2})\s*(?::\s*([0-5]\d)|(?:h|giờ)(?:\s*([0-5]\d)(?: phút)?)?)'
    r'(?= |[.,;!]|$)',
  ).allMatches(text);
  if (starts.isEmpty) {
    final normalized = text.replaceAll(RegExp(r'[.!]+$'), '').trim();
    if (RegExp(r'\brảnh\b').allMatches(normalized).length != 1) {
      return null;
    }
    if (RegExp(r'\b(?:đến|tới|từ)\s+\d{1,2}(?:h|:)').hasMatch(normalized)) {
      return null;
    }
    final rel = RegExp(
      r'\b(?:rảnh\s+(?:(?:từ\s+)?(\d{1,4})\s*phút\s+nữa|(?:từ\s+)?sau\s+(\d{1,4})\s*phút(?:\s+nữa)?)|(\d{1,4})\s*phút\s+nữa\s*,?\s*(?:mình\s+|tôi\s+)?(?:sẽ\s+)?rảnh)\b',
    ).firstMatch(normalized);
    if (rel == null) return null;
    final tail = normalized.substring(rel.end).trim();
    if (tail.isNotEmpty &&
        !RegExp(r'^[,;.]\s*(?:hạn|cần|phải|trước)\b').hasMatch(tail)) {
      return null;
    }
    final delay = int.tryParse(rel[1] ?? rel[2] ?? rel[3] ?? '') ?? 0;
    if (delay <= 0 || delay >= 1440) return null;
    final start = now.toLocal().add(Duration(minutes: delay));
    if (deadline != null && !start.isBefore(deadline)) return null;
    return start;
  }
  if (starts.length != 1) return null;
  final match = starts.single;
  final hour = int.parse(match[1]!);
  final minute = int.parse(match[2] ?? match[3] ?? '0');
  final before = text.substring(0, match.start).split(RegExp(r'[.,;!]')).last;
  final after = text.substring(match.end).trimLeft();
  if (hour > 23 ||
      (hour > 0 && hour < 7 && match[1]!.length == 1) ||
      RegExp(r'^(?:[-–—]|đến|tới|kém|rưỡi|\d|sáng|trưa|chiều|tối|đêm)')
          .hasMatch(after) ||
      RegExp(r'(?:hạn|deadline|kết thúc|nộp|trước|xong)(?: |$)')
          .hasMatch(before)) {
    return null;
  }
  final tomorrow = RegExp(r'(?:^| )(?:ngày )?mai(?: |$)').hasMatch(before) ||
      RegExp(r'^(?:ngày )?mai(?=[ ,.;!]|$)').hasMatch(after);
  final local = now.toLocal();
  final start = DateTime(
    local.year,
    local.month,
    local.day + (tomorrow ? 1 : 0),
    hour,
    minute,
  );
  if (!start.isAfter(local) ||
      (deadline != null && !start.isBefore(deadline))) {
    return null;
  }
  return start;
}
