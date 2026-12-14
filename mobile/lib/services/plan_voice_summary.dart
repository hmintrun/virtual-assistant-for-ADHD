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
    final nowLocal = now.toLocal();
    final day = DateTime.utc(local.year, local.month, local.day);
    final today = DateTime.utc(nowLocal.year, nowLocal.month, nowLocal.day);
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
      parts.add(feasible
          ? 'Mình đã xếp lịch cho $title rồi nè.'
          : 'Mình chưa xếp đủ lịch cho $title.');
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
            : 'Bước $label, $stepTitle, lúc ${_spokenStepTime(start, clock, first: i == 0, firstStepStart: spoken.first.start)}.');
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
    return _capForTts(
      parts.join(' '),
      priorityPrefixes: const ['Vẫn kịp trước '],
    );
  }

  /// Màn "Tóm tắt công việc" (UF1): Melbel đọc lại những gì đã ghi nhận,
  /// nói rõ còn thiếu gì, và nhắc có thể sửa tay hoặc nói.
  static String draftRecap({
    required String title,
    required String scope,
    DateTime? deadline,
    List<({DateTime start, DateTime end})> slots = const [],
    bool hasAvailability = false,
    String? reviewQuestion,
    List<String> reviewQuestions = const [],
    bool isFeasibilityAdjustment = false,
    bool hasPendingChanges = false,
    DateTime? now,
  }) {
    final clock = now ?? DateTime.now();
    final parts = <String>['Mình ghi nhận được như này nè.'];
    final cleanTitle = title.trim();
    if (cleanTitle.isNotEmpty) parts.add('Việc $cleanTitle.');
    final cleanScope = scope.trim();
    if (cleanScope.isNotEmpty) parts.add('Phạm vi, $cleanScope.');
    if (deadline != null) {
      parts.add('Hạn chót ${spokenMoment(deadline, clock)}.');
    }
    if (slots.isNotEmpty) {
      const maxSlots = 3;
      final spoken = [
        for (final slot in slots.take(maxSlots))
          spokenDay(slot.start, clock) == spokenDay(slot.end, clock)
              ? '${spokenTime(slot.start)} đến ${spokenTime(slot.end)} ${spokenDay(slot.start, clock)}'
              : '${spokenMoment(slot.start, clock)} đến ${spokenMoment(slot.end, clock)}',
      ];
      final more = slots.length > maxSlots
          ? ', và ${slots.length - maxSlots} khung nữa'
          : '';
      parts.add('Giờ rảnh ${spoken.join(', ')}$more.');
    } else if (hasAvailability) {
      // Giờ rảnh đến từ lịch hằng tuần / Google Calendar, không có khung sửa tay.
      parts.add('Giờ rảnh lấy theo lịch rảnh của bạn.');
    }
    // Đọc đủ các câu hỏi đang chặn (gộp 1 vòng như UF1), tối đa 3 câu cho ngắn;
    // loại bỏ câu trùng hoặc hỏi lại đúng trường vừa nêu trong "Bạn còn thiếu...".
    final questions = _dedupeRecapQuestions(
      [reviewQuestion ?? '', ...reviewQuestions],
      missingFields: {
        if (cleanTitle.isEmpty) 'title',
        if (cleanScope.isEmpty) 'scope',
        if (slots.isEmpty && !hasAvailability) 'availability',
        if (deadline == null) 'time_constraint',
      },
    );
    final hasSpecificAvailabilityPrompt = questions.any((q) {
      final lower = q.toLowerCase();
      return _preservesAvailabilityDetail(lower) &&
          (lower.contains('rảnh') || lower.contains('bắt đầu lúc'));
    });
    final missing = [
      if (cleanTitle.isEmpty) 'tên công việc',
      if (cleanScope.isEmpty) 'phạm vi',
      if (slots.isEmpty && !hasAvailability && !hasSpecificAvailabilityPrompt)
        'giờ rảnh',
      if (deadline == null) 'hạn chót',
    ];
    if (missing.isNotEmpty) {
      final list = missing.length == 1
          ? missing.single
          : '${missing.sublist(0, missing.length - 1).join(', ')} và ${missing.last}';
      parts.add('Bạn còn thiếu $list.');
    }
    parts.addAll(questions);
    final readyPrompt = isFeasibilityAdjustment
        ? (hasPendingChanges
            ? 'Mình đã cập nhật thông tin mới. Bạn bấm Tạo phương án để kiểm tra lại xem lịch đã đủ giờ chưa nhé.'
            : 'Bạn thêm giờ rảnh hoặc chỉnh phạm vi rồi bấm Tạo phương án để kiểm tra lại lịch nhé.')
        : 'Đã đủ thông tin. Bạn bấm Tạo phương án, hoặc chạm Chỉnh sửa rồi nói thêm với mình nhé.';
    parts.add(missing.isEmpty && questions.isEmpty
        ? readyPrompt
        : 'Bạn sửa tay ở trên, hoặc chạm Chỉnh sửa rồi nói với mình nhé.');
    return _capForTts(
      parts.join(' '),
      priorityPrefixes: [
        ...questions,
        'Bạn còn thiếu ',
        'Hạn chót ',
        'Giờ rảnh ',
        'Tối nay ',
        'Bạn muốn bắt đầu lúc ',
        'Bạn rảnh đến ',
        'Bạn rảnh từ ',
      ],
    );
  }

  static List<String> _dedupeRecapQuestions(
    List<String> rawQuestions, {
    required Set<String> missingFields,
  }) {
    final seenKeys = <String>{};
    final result = <String>[];
    for (final raw in rawQuestions) {
      final collapsed = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
      if (collapsed.isEmpty) continue;
      final sentences = collapsed
          .split(RegExp(r'(?<=[.?!])\s+'))
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .toList(growable: false);
      final keptSentences = <String>[];
      for (final sentence in sentences) {
        final key = _normalizeRecapKey(sentence);
        if (key.isEmpty || seenKeys.contains(key)) continue;
        if (missingFields.isNotEmpty &&
            _isRedundantMissingFieldPrompt(sentence, missingFields)) {
          continue;
        }
        seenKeys.add(key);
        keptSentences.add(sentence);
      }
      if (keptSentences.isEmpty) continue;
      result.add(keptSentences.join(' '));
      if (result.length >= 3) break;
    }
    return result;
  }

  static String _normalizeRecapKey(String text) => text
      .toLowerCase()
      .replaceAll(RegExp(r'[^\p{L}\p{N}\s]+', unicode: true), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();

  static bool _preservesAvailabilityDetail(String lower) => RegExp(
        r'(?:\d+\s*(?:h|giờ|:)|(?:một|hai|ba|bốn|năm|sáu|bảy|tám|chín|mười) giờ|\b(?:tối\s+nay|sáng\s+nay|chiều\s+nay|trưa\s+nay|hôm\s+nay|ngày\s+mai|sáng\s+mai|chiều\s+mai|tối\s+mai)\b|ngày\s+\d{1,2}/\d{1,2})',
      ).hasMatch(lower);

  static bool _isRedundantMissingFieldPrompt(
    String sentence,
    Set<String> missingFields,
  ) {
    final lower =
        sentence.toLowerCase().replaceAll('kết quả hoặc sản phẩm', '');
    // “Rảnh từ 22h30 đến mấy giờ?” hoặc “Tối nay bạn rảnh từ mấy giờ đến mấy giờ?”
    // giữ lại dữ kiện đã nghe. Chỉ bỏ câu hỏi chung trùng với các trường vừa nêu.
    if (_preservesAvailabilityDetail(lower)) {
      return false;
    }
    const keepKeywords = [
      'trùng',
      'xung đột',
      'vượt',
      'quá hạn',
      'đã qua',
      'sau hạn chót',
      'dời hạn',
      'nằm ngoài',
      'không kịp',
      'lịch bận',
      'mâu thuẫn',
      'giữ',
      'hiện tại',
      'đề xuất',
      'sửa thành',
      'cập nhật',
      'chọn',
      'hoặc',
      'làm rõ',
      'cụ thể hơn',
      'hay ',
    ];
    if (keepKeywords.any(lower.contains)) return false;

    final mentioned = <String>{};
    if (lower.contains('tên công việc')) mentioned.add('title');
    if (const [
      'phạm vi',
      'bao nhiêu chương',
      'bao nhiêu trang',
      'đầu ra',
      'kết quả mong muốn',
      'kết quả hoặc sản phẩm',
      'đạt kết quả gì',
      'kết quả gì',
      'scope',
    ].any(sentence.toLowerCase().contains)) {
      mentioned.add('scope');
    }
    if (const [
      'giờ rảnh',
      'thời gian rảnh',
      'khung giờ',
      'khi nào bạn rảnh',
      'lúc nào bạn rảnh',
      'rảnh ngày nào',
      'bạn rảnh ngày',
      'bạn rảnh từ mấy giờ',
      'rảnh vào',
      'rảnh lúc',
      'rảnh từ',
      'free time',
    ].any(lower.contains)) {
      mentioned.add('availability');
    }
    if (const [
      'hạn chót',
      'deadline',
      'thời hạn',
      'khi nào cần xong',
      'xong trước',
      'hoàn thành trước',
      'nộp trước',
    ].any(lower.contains)) {
      mentioned.add('time_constraint');
    }
    return mentioned.isNotEmpty && mentioned.every(missingFields.contains);
  }

  static const String draftNeedsDetailPrompt =
      'Bạn muốn sửa thông tin nào? Ví dụ, hạn chót là 9 giờ tối thứ bảy.';

  /// Câu không bao giờ đổi → Backend/app cache được, không tốn thêm lượt Gemini.
  static const String unclearPrompt =
      'Mình chưa nghe rõ, bạn chạm mic nói lại nhé.';
  static const String needsDetailPrompt =
      'Bạn muốn sửa chỗ nào? Ví dụ, dời bước hai sang tối mai.';
  static const String adjustFailedPrompt =
      'Mình chưa sửa được theo ý này. Bạn nói cách khác, hoặc chạm bút chì để sửa bước nhé.';
  static const String noDraftChangePrompt =
      'Muốn làm sớm hơn thì bạn cho mình thêm giờ rảnh sớm hơn nhé. Ví dụ, thêm giờ rảnh 7 giờ đến 9 giờ sáng mai.';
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
    DateTime? deadline,
    DateTime? previousDeadline,
    DateTime? now,
  }) {
    final clock = now ?? DateTime.now();
    final matchedBeforeIndices = <int>{};
    final oldByKey = <String, int>{};
    final oldIndicesByTitle = <String, List<int>>{};
    String norm(String title) => title.trim().toLowerCase();
    for (var i = 0; i < before.length; i++) {
      oldByKey.putIfAbsent(before[i].key, () => i);
      (oldIndicesByTitle[norm(before[i].title)] ??= []).add(i);
    }
    bool sameMoment(DateTime? a, DateTime? b) {
      if (a == null && b == null) return true;
      if (a == null || b == null) return false;
      return a.isAtSameMomentAs(b);
    }

    final changed = <String>[];
    for (var i = 0; i < after.length; i++) {
      final step = after[i];
      final label = i < _ordinals.length ? _ordinals[i] : '${i + 1}';
      final title =
          step.title.trim().isEmpty ? 'bước chưa có tên' : step.title.trim();
      final at = step.start == null
          ? ', chưa xếp giờ'
          : ', lúc ${spokenMoment(step.start!, clock)}';
      int? matchedIdx;
      final byKeyIdx = oldByKey[step.key];
      if (byKeyIdx != null && !matchedBeforeIndices.contains(byKeyIdx)) {
        matchedIdx = byKeyIdx;
      } else {
        final candidates = oldIndicesByTitle[norm(step.title)];
        if (candidates != null) {
          for (final idx in candidates) {
            if (!matchedBeforeIndices.contains(idx)) {
              matchedIdx = idx;
              break;
            }
          }
        }
      }
      final previous = matchedIdx != null ? before[matchedIdx] : null;
      if (matchedIdx != null) {
        matchedBeforeIndices.add(matchedIdx);
      }
      if (previous == null) {
        changed.add(
          step.start == null
              ? 'Thêm bước $label, $title.'
              : 'Thêm bước $label, $title$at.',
        );
        continue;
      }
      final moved = !sameMoment(previous.start, step.start);
      final resized = previous.minutes != step.minutes && step.minutes > 0;
      final renamed = previous.title.trim() != step.title.trim();
      if (!moved && !resized && !renamed) continue;
      final detail = StringBuffer('Bước $label, $title');
      if (resized) detail.write(', làm ${step.minutes} phút');
      if (moved) detail.write(at);
      detail.write('.');
      changed.add(detail.toString());
    }
    final removed = before.length - matchedBeforeIndices.length;
    final deadlineMoved = deadline != null &&
        previousDeadline != null &&
        !deadline.isAtSameMomentAs(previousDeadline);
    if (changed.isEmpty && removed == 0 && !deadlineMoved) {
      return 'Mình chưa thấy kế hoạch thay đổi. $needsDetailPrompt';
    }
    final parts = <String>[
      feasible
          ? 'Mình sửa xong rồi nè.'
          : 'Mình đã cập nhật lại, nhưng lịch vẫn chưa đủ giờ.',
    ];
    if (deadlineMoved) {
      parts.add('Hạn mới là ${spokenMoment(deadline, clock)}.');
    }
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
    return _capForTts(
      parts.join(' '),
      priorityPrefixes: const ['Hạn mới là '],
    );
  }

  static String _capForTts(
    String text, {
    int maxChars = 580,
    List<String> priorityPrefixes = const [],
  }) {
    final cleaned = text.trim();
    if (cleaned.length <= maxChars) return cleaned;
    final sentences = cleaned
        .split(RegExp(r'(?<=[.?!])\s+'))
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    if (sentences.length >= 2) {
      final tail = sentences.last;
      if (tail.length < maxChars - 20) {
        final selected = <int>{};
        var usedLen = tail.length;
        for (var i = 0; i < sentences.length - 1; i++) {
          final s = sentences[i];
          if (priorityPrefixes.any(s.startsWith) &&
              usedLen + 1 + s.length <= maxChars) {
            selected.add(i);
            usedLen += 1 + s.length;
          }
        }
        for (var i = 0; i < sentences.length - 1; i++) {
          if (selected.contains(i)) continue;
          final next = sentences[i];
          if (usedLen + 1 + next.length <= maxChars) {
            selected.add(i);
            usedLen += 1 + next.length;
          }
        }
        if (selected.isNotEmpty) {
          final sorted = selected.toList()..sort();
          final body = sorted.map((i) => sentences[i]).join(' ');
          return '$body $tail';
        }
      }
    }
    var end = maxChars - 1;
    if (end > 0 && end < cleaned.length) {
      final lastUnit = cleaned.codeUnitAt(end - 1);
      if (lastUnit >= 0xD800 && lastUnit <= 0xDBFF) {
        end--;
      }
    }
    final slice = cleaned.substring(0, end);
    final lastSpace = slice.lastIndexOf(' ');
    final head = lastSpace > maxChars ~/ 2 ? slice.substring(0, lastSpace) : slice;
    return '${head.replaceFirst(RegExp(r'[,;:\s]+$'), '')}.';
  }

  /// Bước đầu đọc kèm ngày; các bước sau chỉ thêm ngày khi khác ngày bước đầu.
  static String _spokenStepTime(
    DateTime start,
    DateTime now, {
    required bool first,
    DateTime? firstStepStart,
  }) {
    if (first) return spokenMoment(start, now);
    final day = spokenDay(start, now);
    final anchorDay =
        firstStepStart != null ? spokenDay(firstStepStart, now) : 'hôm nay';
    return day == anchorDay ? spokenTime(start) : '${spokenTime(start)} $day';
  }
}
