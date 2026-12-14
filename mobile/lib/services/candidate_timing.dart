/// Thời gian cần dành cho UF2. Chỉ dùng để trình bày, không ghi đè
/// work_seconds hay ước lượng của bước khi chốt lịch.
class CandidateTiming {
  const CandidateTiming({
    required this.seconds,
    this.restSeconds = 0,
    this.mismatch = false,
  });

  final int seconds;
  final int restSeconds;
  final bool mismatch;

  static int _seconds(Object? n) =>
      n is num && n.isFinite && n > 0 ? n.toInt() : 0;

  factory CandidateTiming.session(Map<String, dynamic> s) {
    final duration = _seconds(s['duration_seconds']);
    final work = _seconds(s['work_seconds']);
    final rest = _seconds(s['rest_seconds']);
    final start = DateTime.tryParse(s['scheduled_start']?.toString() ?? '');
    final end = DateTime.tryParse(s['scheduled_end']?.toString() ?? '');
    final span =
        start != null && end != null ? end.difference(start).inSeconds : null;
    // Hợp đồng CandidateSession: duration = end - start = work + rest.
    // Với dữ liệu cũ, ưu tiên khung đã xếp khi thiếu duration.
    final total = duration > 0
        ? duration
        : span != null && span > 0
            ? span
            : work + rest;
    return CandidateTiming(
      seconds: total,
      restSeconds: rest <= total ? rest : 0,
      mismatch: (span != null && span != total) ||
          (work > 0 && s['rest_seconds'] is num && work + rest != total) ||
          rest > total,
    );
  }

  factory CandidateTiming.scheduled(Iterable<Map<String, dynamic>> sessions) {
    var seconds = 0;
    var rest = 0;
    var mismatch = false;
    for (final session in sessions) {
      final slot = CandidateTiming.session(session);
      seconds += slot.seconds;
      rest += slot.restSeconds;
      mismatch |= slot.mismatch;
    }
    return CandidateTiming(
        seconds: seconds, restSeconds: rest, mismatch: mismatch);
  }

  /// Bước chưa có lịch chỉ lấy thời gian đã điều chỉnh nếu máy chủ cung cấp.
  /// Không tính lại hệ số đệm và không tự dự đoán nghỉ.
  static int estimatedSeconds(Map<String, dynamic> step) {
    final work = _seconds(step['buffered_work_seconds']);
    if (work > 0) return work;
    final base = _seconds(step['estimated_base_seconds']);
    return base == 0 ? 0 : base + _seconds(step['buffer_extra_seconds']);
  }

  static String label(int seconds) {
    if (seconds <= 0) return 'Chưa có thời lượng';
    final minutes = seconds ~/ 60;
    final remainder = seconds % 60;
    if (minutes == 0) return '$remainder giây';
    if (remainder == 0) return '$minutes phút';
    return '$minutes phút $remainder giây';
  }

  String get duration => label(seconds);

  String get detail => duration;
}

/// UF2 dùng cùng số giây cho thẻ, bảng giải thích và lời đọc.
/// Thời gian làm chưa xếp không phải phần quỹ rảnh còn thiếu.
class CandidateBudget {
  const CandidateBudget(this.data);
  final Map<String, dynamic> data;

  int get missing => CandidateTiming._seconds(data['deficit_seconds']);
  int get pending => CandidateTiming._seconds(data['unscheduled_seconds']);

  int total(CandidateTiming booked, int remaining) {
    final required = CandidateTiming._seconds(data['required_seconds']);
    if (data['fully_scheduled'] == true &&
        missing == 0 &&
        pending == 0 &&
        remaining == 0 &&
        required > 0) {
      return required;
    }
    return booked.seconds + remaining;
  }

  String? get reason {
    final code = missing > 0 ? 'TOTAL_DEFICIT' : 'FRAGMENTED_FREE_SLOTS';
    final blockers = data['blocking_reasons'];
    if (blockers is List) {
      for (final entry in blockers.whereType<Map>()) {
        final message = entry['message'];
        if (entry['code'] == code &&
            message is String &&
            message.trim().isNotEmpty) {
          return message.trim();
        }
      }
    }
    if (missing > 0) {
      final available = data['available_seconds'];
      if (available is num && available >= 0) {
        final free = available == 0
            ? '0 phút'
            : CandidateTiming.label(available.toInt());
        return 'Thiếu ít nhất ${CandidateTiming.label(missing)} vì chỉ còn $free rảnh trước hạn.';
      }
      return 'Còn thiếu khoảng ${CandidateTiming.label(missing)} trước hạn chót.';
    }
    if (pending > 0) {
      return 'Còn ${CandidateTiming.label(pending)} làm việc chưa xếp được vào các khung rảnh trước hạn.';
    }
    return null;
  }
}
