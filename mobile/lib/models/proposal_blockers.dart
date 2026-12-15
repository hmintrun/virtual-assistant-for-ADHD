import 'focus_session_model.dart';

/// UF6 phân biệt thiếu thời lượng với thiếu một khoảng rảnh liên tục.
class ProposalBlockers {
  ProposalBlockers(this._data);
  final Map? _data;

  Iterable<Map> _rows(String key) =>
      (_data?[key] as List? ?? const []).whereType<Map>();
  Iterable<Map> get _details => _rows('blocking_details');
  Iterable<Map> get _reasons => _rows('blocking_reasons');
  static final _isoTimestampRe = RegExp(
    r'\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?(?:Z|[+-]\d\d:\d\d)?',
  );

  static String _formatClockDate(DateTime dt) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(dt.hour)}:${two(dt.minute)} ngày ${two(dt.day)}/${two(dt.month)}/${dt.year}';
  }

  Iterable<String> get messages sync* {
    for (final reason in _reasons) {
      final message = (reason['message'] as String?)?.trim() ?? '';
      if (message.isEmpty) continue;
      final code = reason['code'];
      if (code == 'FRAGMENTED_FREE_SLOTS' &&
          message.startsWith('Phiên cần một khe liên tục') &&
          _details.any((d) =>
              d['code'] == code &&
              d['required_slot_seconds'] is num &&
              d['longest_slot_seconds'] is num)) {
        continue;
      }
      if (code == 'DEADLINE_EXCEEDED' &&
          RegExp(r'\d{4}-\d\d-\d\dT').hasMatch(message) &&
          _details.any((d) => d['deadline'] != null)) {
        continue;
      }
      final parsedTimes = _isoTimestampRe
          .allMatches(message)
          .map((m) => DateTime.tryParse(m[0]!)?.toLocal())
          .whereType<DateTime>()
          .toList();
      if (parsedTimes.length >= 2 &&
          !parsedTimes[0].isBefore(parsedTimes[1])) {
        if (hasClosedWindow) {
          // describe() đã phát câu "Đã qua hạn chót …" / "Không còn khung giờ trước hạn chót …".
          continue;
        }
        final limit = parsedTimes[1];
        yield limit.isAfter(DateTime.now())
            ? 'Không còn khung giờ trước hạn chót ${_formatClockDate(limit)}'
            : 'Đã qua hạn chót ${_formatClockDate(limit)}';
        continue;
      }
      yield message.replaceAllMapped(_isoTimestampRe, (match) {
        final dt = DateTime.tryParse(match[0]!)?.toLocal();
        if (dt == null) return match[0]!;
        return _formatClockDate(dt);
      });
    }
  }

  late final codes = {..._details, ..._reasons}
      .map((row) => row['code'])
      .whereType<String>()
      .toSet();

  DateTime? _date(Object? value) =>
      value is String ? DateTime.tryParse(value)?.toLocal() : null;

  bool _closedWindow(Map detail) {
    final from = _date(detail['earliest_start']);
    final until = _date(detail['deadline']);
    return from != null && until != null && !from.isBefore(until);
  }

  bool get hasClosedWindow => _details.any(_closedWindow);
  bool get hasConstraint => codes.isNotEmpty || hasClosedWindow;
  bool get canConfirm =>
      _data?['confirmable'] == true &&
      const {null, 'valid', 'feasible'}.contains(_data?['status']) &&
      ((_data?['deficit_seconds'] as num?) ?? 0) <= 0 &&
      !hasConstraint;

  int get shortage {
    final deficit = (_data?['deficit_seconds'] as num?)?.toInt() ?? 0;
    if (deficit <= 0) return 0;
    final required = _data?['required_seconds'];
    final available = (_data?['breakdown'] as Map?)?['net_available_seconds'] ??
        _data?['available_seconds'];
    // Backend cũ dùng 1 giây khi không xếp được phiên, kể cả khi đủ giờ.
    // Với #139, thời gian thiếu có thể tính riêng theo khung của từng việc.
    if (deficit == 1) {
      final confirmed = _data?['status'] == 'deficit' ||
          (required is num &&
              (_details.isNotEmpty ||
                  available is num && required > available));
      if (!confirmed) return 0;
    }
    return deficit;
  }

  String get headline {
    if (shortage > 0) {
      return shortage < 60
          ? 'Thiếu dưới 1 phút'
          : 'Thiếu ${(shortage / 60).ceil()} phút';
    }
    if (codes.contains('FRAGMENTED_FREE_SLOTS')) {
      return 'Chưa có khung giờ đủ dài';
    }
    if (codes.contains('INTER_SESSION_GAP')) {
      return 'Chưa đủ khoảng nghỉ giữa các phiên';
    }
    if (codes.contains('SESSION_REST')) {
      return 'Chưa đủ chỗ cho giờ nghỉ trong phiên';
    }
    if (codes.contains('EARLIEST_START')) return 'Vướng giờ bắt đầu sớm nhất';
    if (codes.contains('DEADLINE_EXCEEDED')) return 'Phiên vượt hạn chót';
    if (codes.contains('MAX_DAILY_WORK_EXCEEDED')) {
      return 'Đã chạm giới hạn làm việc trong ngày';
    }
    if (codes.any((c) => c.startsWith('OVERLAPS_'))) {
      return 'Khung giờ bị trùng lịch';
    }
    if (codes.contains('STEP_ORDER_VIOLATION')) return 'Vướng thứ tự các bước';
    if (codes.contains('INSUFFICIENT_AVAILABILITY')) {
      return 'Chưa có khung giờ phù hợp';
    }
    return 'Chưa thể xếp lại lịch';
  }

  String get hint {
    if (codes.contains('FRAGMENTED_FREE_SLOTS')) {
      return 'Chọn một khung giờ rảnh liên tục dài hơn.';
    }
    if (codes.contains('INTER_SESSION_GAP') || codes.contains('SESSION_REST')) {
      return 'Chọn khung giờ có đủ thời gian làm và nghỉ.';
    }
    if (codes.contains('EARLIEST_START')) {
      return 'Chọn khung giờ rảnh muộn hơn.';
    }
    if (codes.contains('MAX_DAILY_WORK_EXCEEDED')) {
      return 'Chọn giờ rảnh vào ngày khác.';
    }
    if (codes.contains('STEP_ORDER_VIOLATION')) {
      return 'Chọn giờ sau khi hoàn thành bước trước.';
    }
    if (codes.contains('DEADLINE_EXCEEDED')) {
      return 'Chọn một khung trước hạn chót.';
    }
    if (codes.any((c) => c.startsWith('OVERLAPS_'))) {
      return 'Chọn giờ rảnh ngoài các phiên hoặc sự kiện đã có.';
    }
    return shortage > 0
        ? 'Mở thêm giờ rảnh để xếp lại lịch (công việc đã chốt chưa hỗ trợ đổi hạn chót trực tiếp).'
        : 'Kiểm tra lại khung giờ và các phiên đã chốt.';
  }

  String describe(
      {required String Function(DateTime) formatTime,
      FocusSessionInfo? session}) {
    final lines = <String>{...messages};
    for (final item in _details) {
      final from = _date(item['earliest_start']);
      final until = _date(item['deadline']);
      final need = item['required_slot_seconds'];
      final longest = item['longest_slot_seconds'];
      final parts = [
        if (session != null && item['session_id'] == session.sessionId)
          session.stepTitle,
        if (until != null && _closedWindow(item))
          until.isAfter(DateTime.now())
              ? 'Không còn khung giờ trước hạn chót ${formatTime(until)}'
              : 'Đã qua hạn chót ${formatTime(until)}'
        else ...[
          if (from != null) 'Từ ${formatTime(from)}',
          if (until != null) 'đến ${formatTime(until)}',
        ],
        if (need is num) 'cần ${(need / 60).ceil()} phút liên tục',
        if (longest is num) 'khung dài nhất ${(longest / 60).floor()} phút',
      ];
      if (parts.isNotEmpty) lines.add('${parts.join(' · ')}.');
    }
    return lines.join('\n');
  }
}
