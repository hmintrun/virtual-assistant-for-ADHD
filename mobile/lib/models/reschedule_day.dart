/// Guard an unambiguous day in UF6 before sending a request or accepting a
/// different date. Leave ranges and scheduling decisions to the server.
class RescheduleDay {
  const RescheduleDay(this.day, this.error);
  final DateTime? day;
  final String? error;

  static String label(DateTime d) =>
      '${d.day.toString().padLeft(2, '0')}/${d.month.toString().padLeft(2, '0')}/${d.year}';

  static final _date = RegExp(
    r'(?:^|[^\d:/-])(\d{1,2})(?:\s*/\s*|-(?=\d{1,2}-\d{4}\b)|\s+tháng\s+)(\d{1,2})(?:(?:\s*[/-]\s*|\s+năm\s+)(\d{4}))?\b',
    caseSensitive: false,
  );

  static RescheduleDay parse(String? input,
      {DateTime? deadline, DateTime? now}) {
    const none = RescheduleDay(null, null);
    final text = (input ?? '').trim().toLowerCase();
    if (text.isEmpty) return none;
    final local = (now ?? DateTime.now()).toLocal();
    final today = DateTime(local.year, local.month, local.day);
    final matches = _date.allMatches(text).toList();
    final tomorrow = text.contains('ngày mai');
    if (matches.length > 1 || (tomorrow && matches.isNotEmpty)) return none;
    DateTime day;
    if (matches.isNotEmpty) {
      final match = matches.single;
      final d = int.parse(match[1]!);
      final m = int.parse(match[2]!);
      final year = int.tryParse(match[3] ?? '');
      day = DateTime(year ?? today.year, m, d);
      if (day.day != d || day.month != m) {
        return const RescheduleDay(
            null, 'Ngày không hợp lệ. Nhập ngày theo dạng DD/MM/YYYY.');
      }
      if (year == null && day.isBefore(today)) return none;
      if (day.isBefore(today)) {
        return RescheduleDay(
            day, 'Ngày ${label(day)} đã qua. Kiểm tra lại năm nhé.');
      }
    } else if (tomorrow) {
      day = DateTime(today.year, today.month, today.day + 1);
    } else {
      return none;
    }
    if (deadline != null && !day.isBefore(deadline)) {
      return RescheduleDay(day,
          'Ngày ${label(day)} vượt hạn ${label(deadline.toLocal())}. Chọn ngày sớm hơn.');
    }
    return RescheduleDay(day, null);
  }

  bool accepts(DateTime start) {
    final local = start.toLocal();
    return day == null ||
        (day!.year == local.year &&
            day!.month == local.month &&
            day!.day == local.day);
  }
}
