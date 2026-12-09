/// Hiểu câu nói ngắn ở màn duyệt kế hoạch (UF2) bằng luật từ khóa trên máy:
/// "chốt", "để sau" xử lý tức thì, không tốn lượt AI. Chỉ câu muốn SỬA mới gửi
/// lên Backend (`user_instruction`) để AI hiểu ý và Python xếp lại lịch.
enum PlanVoiceIntent {
  /// Đồng ý chốt kế hoạch ("ok", "chốt đi", "được rồi").
  confirm,

  /// Lưu nháp, xem lại sau ("để sau", "lát nữa").
  later,

  /// Yêu cầu sửa cụ thể → gửi nguyên câu cho AI.
  adjust,

  /// Chê nhưng chưa nói sửa gì ("không ổn", "chưa được") → hỏi lại cụ thể.
  needsDetail,

  /// Không nghe rõ / quá ngắn.
  unclear,
}

abstract final class PlanVoiceIntentParser {
  static PlanVoiceIntent classify(String transcript) {
    final text = _fold(transcript);
    final words = text.split(' ').where((w) => w.isNotEmpty).toList();
    if (words.isEmpty) return PlanVoiceIntent.unclear;
    final padded = ' ${words.join(' ')} ';
    bool has(Iterable<String> phrases) =>
        phrases.any((phrase) => padded.contains(' $phrase '));
    final wantsChange = has(_changeWords) || RegExp(r'\d').hasMatch(text);

    // Câu hỏi ("có chốt được à", "ổn không") → không bao giờ tự chốt/để sau.
    if (_isQuestion(transcript, words)) {
      return wantsChange && words.length >= 3
          ? PlanVoiceIntent.adjust
          : PlanVoiceIntent.unclear;
    }
    // Có vế điều kiện/ngoại lệ ("xếp lịch đi nhưng đổi hạn") → là yêu cầu sửa.
    if (has(_contrast)) {
      return words.length >= 3 ? PlanVoiceIntent.adjust : PlanVoiceIntent.unclear;
    }

    final negated = has(_negations) || _negatedAction.hasMatch(padded);
    if (has(_later) && !_negatedAction.hasMatch(padded)) {
      return PlanVoiceIntent.later;
    }
    if (!negated && has(_proceed)) return PlanVoiceIntent.confirm;
    if (wantsChange && words.length >= 2) return PlanVoiceIntent.adjust;
    if (negated) return PlanVoiceIntent.needsDetail;
    // Câu đồng ý thường rất ngắn; câu dài mà có "ok" dễ là yêu cầu kèm theo.
    if (has(_confirm) && words.length <= 7) return PlanVoiceIntent.confirm;
    if (words.length >= 3) return PlanVoiceIntent.adjust;
    return PlanVoiceIntent.unclear;
  }

  static bool _isQuestion(String raw, List<String> words) {
    if (raw.contains('?')) return true;
    // "không" / "chưa" đứng một mình là chê, không phải câu hỏi.
    if (words.length < 2) return false;
    if (_questionTail.contains(words.last)) return true;
    // "có … được không/à", "phải không".
    return _questionTail.contains('${words[words.length - 2]} ${words.last}');
  }

  /// Từ cuối câu biến câu thành câu hỏi (đã bỏ dấu): à, hả, nhỉ, sao, không, chưa…
  static const _questionTail = {
    'a',
    'ha',
    'nhi',
    'sao',
    'chu',
    'khong',
    'ko',
    'chua',
    'phai khong',
    'duoc khong',
    'khong vay',
    'the nao',
  };

  /// Vế đối lập → câu có yêu cầu kèm theo, không phải đồng ý trọn.
  static const _contrast = [
    'nhung',
    'nhung ma',
    'tru',
    'ngoai tru',
    'chi tru',
    'rieng',
    'chi co dieu',
  ];

  /// "đừng/không/chưa" đứng ngay trước hành động: "đừng để sau", "đừng chốt".
  /// (Không gộp "dung" vào [_negations] vì "đúng rồi" cũng bỏ dấu thành "dung".)
  static final RegExp _negatedAction = RegExp(
    r' (dung|khong|ko|chua|khoan) (de sau|de mai|xem sau|tinh sau|lat nua|chot|xac nhan|duyet|luu|tao phuong an) ',
  );

  /// "Phạm vi là chương 1 và 2, hạn chót…" → "chương 1 và 2". Đọc ngay trên
  /// máy để phạm vi vẫn được ghi khi AI phân tích câu đang lỗi/quá tải.
  static String? scopeFrom(String transcript) {
    final match = RegExp(
      r'(?:phạm vi|pham vi)\s*(?:là|la|gồm|gom|:)?\s*(.+)',
      caseSensitive: false,
    ).firstMatch(transcript);
    if (match == null) return null;
    var value = match.group(1)!;
    final stop = RegExp(
      r'[,.;]?\s*(?:hạn chót|han chot|hạn|deadline|giờ rảnh|gio ranh|rảnh|ranh)\b',
      caseSensitive: false,
    ).firstMatch(value);
    if (stop != null) value = value.substring(0, stop.start);
    value = value.replaceAll(RegExp(r'[\s,.;]+$'), '').trim();
    return value.isEmpty ? null : value;
  }

  /// Câu đổi hạn chót / giờ rảnh / làm sớm-muộn hơn: thuộc bản tóm tắt UF1
  /// (không sửa được bằng lệnh sửa bước UF2) → sửa tóm tắt rồi xếp lại.
  static bool touchesDraft(String transcript) {
    final padded = ' ${_fold(transcript)} ';
    return _draftWords.any((phrase) => padded.contains(' $phrase '));
  }

  static const _draftWords = [
    'han',
    'han chot',
    'deadline',
    'gia han',
    'ranh',
    'gio ranh',
    'them gio',
    'don lich',
    'don len',
    'don som',
    'lui lich',
    'som hon',
    'muon hon',
    'tre hon',
    'bat dau tu',
    'bat dau luc',
  ];

  /// Đi tiếp (màn tóm tắt: "tạo phương án đi").
  static const _proceed = [
    'tao phuong an',
    'tiep tuc',
    'xep lich di',
    'chia viec di',
    'lam tiep',
  ];

  static const _later = [
    'de sau',
    'lat nua',
    'luc khac',
    'tinh sau',
    'xem sau',
    'chut nua',
    'de mai',
    'de toi tinh',
  ];

  static const _negations = [
    'khong',
    'chua',
    'khoan',
    'ko',
    'k on',
    'hong',
  ];

  static const _confirm = [
    'ok',
    'oke',
    'okay',
    'okela',
    'on',
    'on roi',
    'duoc',
    'duoc roi',
    'dung roi',
    'dong y',
    'chot',
    'xac nhan',
    'duyet',
    'vay di',
    'lam vay di',
    'tot',
    'tot roi',
    'chuan',
    'yes',
    'u',
    'uh',
    'um',
  ];

  /// Từ báo hiệu muốn đổi bước/giờ/thời lượng.
  static const _changeWords = [
    'buoc',
    'doi',
    'chuyen',
    'sua',
    'tach',
    'gop',
    'them',
    'bot',
    'bo',
    'xoa',
    'sang',
    'som',
    'muon',
    'tre',
    'mai',
    'sang mai',
    'toi nay',
    'toi mai',
    'buoi toi',
    'trua',
    'chieu',
    'gio',
    'phut',
    'tieng',
    'thu',
    'lui',
    'len',
    'xuong',
    'ngan',
    'dai',
    'nhanh',
    'cham',
    'truoc',
    'sau',
    'chia',
    'lam lai',
    'xep lai',
    'tuan',
  ];

  /// Viết thường + bỏ dấu tiếng Việt + bỏ dấu câu → so khớp ổn định dù STT
  /// trả có dấu hay không.
  static String _fold(String input) {
    final buffer = StringBuffer();
    for (final rune in input.toLowerCase().runes) {
      final char = String.fromCharCode(rune);
      final mapped = _plain[char];
      if (mapped != null) {
        buffer.write(mapped);
      } else if (RegExp(r'[a-z0-9]').hasMatch(char)) {
        buffer.write(char);
      } else {
        buffer.write(' ');
      }
    }
    return buffer.toString().replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  static final Map<String, String> _plain = () {
    const groups = {
      'a': 'àáạảãâầấậẩẫăằắặẳẵ',
      'e': 'èéẹẻẽêềếệểễ',
      'i': 'ìíịỉĩ',
      'o': 'òóọỏõôồốộổỗơờớợởỡ',
      'u': 'ùúụủũưừứựửữ',
      'y': 'ỳýỵỷỹ',
      'd': 'đ',
    };
    final map = <String, String>{};
    groups.forEach((plain, accented) {
      for (final rune in accented.runes) {
        map[String.fromCharCode(rune)] = plain;
      }
    });
    return map;
  }();
}
