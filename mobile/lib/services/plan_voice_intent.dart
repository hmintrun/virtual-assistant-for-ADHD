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
  // Một số máy nhận “chỉnh bước một” thành “chỉnh buốt một”.
  // Chỉ sửa khi có động từ sửa bước và số thứ tự, giữ nguyên nội dung khác.
  static String stepInstruction(String transcript) =>
      transcript.trim().replaceFirstMapped(
            RegExp(
                r'^(chỉnh|sửa|đổi)\s+buốt\s+(?=(?:\d+|một|hai|ba|bốn|năm|sáu|bảy|tám|chín|mười)(?:\s|$))',
                caseSensitive: false,
                unicode: true),
            (m) => '${m[1]} bước ',
          );

  static PlanVoiceIntent classify(String transcript) {
    final text = _fold(transcript, keepIntentAccents: true);
    if (text.isEmpty) return PlanVoiceIntent.unclear;
    final words = text.split(' ');
    final padded = ' $text ';
    if (_nonOfficialAction.hasMatch(padded)) return PlanVoiceIntent.unclear;
    bool hasIn(String haystack, Iterable<String> phrases) =>
        phrases.any((phrase) => haystack.contains(' $phrase '));
    bool has(Iterable<String> phrases) => hasIn(padded, phrases);
    // Bỏ các cụm "để sau / chốt / tạo phương án" rồi xem phần còn lại có yêu
    // cầu sửa không: "xếp lịch đi rồi sửa bước 2", "để sau và sửa lại" → sửa.
    final remainder = padded.replaceAll(_intentPhrasePattern, ' ');
    final changeTarget = remainder.replaceAll(_nonChangePhrases, ' ');
    final hasChange =
        hasIn(changeTarget, _changeWords) || _digit.hasMatch(changeTarget);

    // Câu hỏi ("có chốt được à", "chốt hả bạn") → không bao giờ tự chốt/để sau.
    if (_isQuestion(transcript, text)) {
      return hasChange && words.length >= 3
          ? PlanVoiceIntent.adjust
          : PlanVoiceIntent.unclear;
    }
    // Vế điều kiện/ngoại lệ ("ok nếu còn chỗ", "chốt nhưng đổi hạn") → sửa.
    if (has(_contrast)) {
      return words.length >= 3
          ? PlanVoiceIntent.adjust
          : PlanVoiceIntent.unclear;
    }
    if (hasChange && words.length >= 2) return PlanVoiceIntent.adjust;
    if (has(_negations) ||
        _negatedAction.hasMatch(padded) ||
        _dismissiveRefusal.hasMatch(padded) ||
        text == 'thoi') {
      return PlanVoiceIntent.needsDetail;
    }
    if (has(_hesitation)) return PlanVoiceIntent.unclear;
    final later = has(_later);
    if (later || has(_proceed) || has(_confirm)) {
      var glue = remainder.replaceAll(' bay gio ', ' ');
      if (_allowedLeadingThoi.hasMatch(padded)) {
        glue = glue.replaceFirst(' thoi ', ' ');
      }
      glue = glue.trim();
      final allowedGlue = later ? _laterGlue : _confirmGlue;
      final onlyGlue = glue.split(' ').where((word) => word.isNotEmpty).every(
            (word) =>
                allowedGlue.contains(word) ||
                (word == 'ma' && words.last == 'ma') ||
                (word == 'co' && has(const ['duoc roi'])),
          );
      if (!onlyGlue) return PlanVoiceIntent.unclear;
      return later ? PlanVoiceIntent.later : PlanVoiceIntent.confirm;
    }
    if (words.length >= 3) return PlanVoiceIntent.adjust;
    return PlanVoiceIntent.unclear;
  }

  /// Cụm ý định, dài trước ngắn sau (để "on roi" được bỏ trước "on").
  static final List<String> _intentPhrases = [
    ..._later,
    ..._proceed,
    ..._confirm
  ]..sort((a, b) => b.length.compareTo(a.length));
  static final _intentPhrasePattern =
      RegExp(' (?:${_intentPhrases.join('|')})(?= )');

  /// Từ đệm, xưng hô và đối tượng trong lệnh như "chốt kế hoạch này giúp mình".
  static const _confirmGlue = {
    ..._trailingFillers,
    'đúng',
    'dung',
    'roi',
    'luon',
    'ngay',
    'lien',
    'nua',
    'tiep',
    'toi',
    'to',
    'moi',
    'nguoi',
    'cho',
    'giup',
    'dum',
    'ho',
    'ke',
    'hoach',
    'phuong',
    'an',
    'lich',
    'viec',
    'buoc',
    'nay',
    'do',
    'day',
    'cai',
    'phan',
    'lam',
    'thay',
    'qua',
  };

  static const _laterGlue = {
    ..._confirmGlue,
    'nhap',
    'de',
    'lat',
    'mai',
    'luc',
    'khac',
    'sau',
    'tinh',
    'noi',
    'tam',
    'luu',
  };

  /// Phân biệt lệnh chốt chính thức với lời chốt tạm hoặc để người nói tự chốt.
  static final _nonOfficialAction = RegExp(
    r' (?:chot (?:nhap|tam)|xac nhan (?:nhap|tam)|xep tam|'
    r'de (?:toi|minh|to|em|anh|chi) (?:tu )?(?:chot|xac nhan|bam|xem)) ',
  );

  static bool _isQuestion(String raw, String normalized) {
    if (raw.contains('?')) return true;
    if (normalized.split(' ').any(_questionParticles.contains)) return true;
    // Bỏ từ xưng hô/đệm cuối câu: "chốt hả bạn", "có được không nhé".
    final core = normalized.replaceFirst(_trailingFillerPattern, '').split(' ');
    // "không" / "chưa" đứng một mình là chê, không phải câu hỏi.
    if (core.length < 2) return false;
    if (_questionTail.contains(core.last)) return true;
    if (_questionTail.contains('${core[core.length - 2]} ${core.last}')) {
      return true;
    }
    // "liệu có ổn", "có nên chốt", "có … được" (cuối câu).
    if (_questionStarts.contains(core.first)) return true;
    final joined = ' ${core.join(' ')} ';
    if (_questionPhrases.any((phrase) => joined.contains(' $phrase ')) ||
        _choiceQuestion.hasMatch(joined) ||
        _canProceedQuestion.hasMatch(joined)) {
      return true;
    }
    return core.first == 'co' && core.last == 'duoc';
  }

  /// Từ mở đầu câu hỏi: "liệu…", "sao…", "tại sao…".
  static const _questionStarts = {'lieu', 'tai', 'sao', 'vi'};

  static const _questionPhrases = [
    'co nen',
    'co phai',
    'cho minh hoi',
    'hay la',
    'lam sao',
    'sao lai',
    'tai sao',
    'vi sao',
    'khi nao',
    'bao gio',
    'luc nao',
    'phuong an nao',
    'cach nao',
    'buoc nao',
    'cho nao',
    'the nao',
  ];

  static final _choiceQuestion = RegExp(r'\S hay (?!nhat\b)\S');
  static final _canProceedQuestion = RegExp(
    r' co (?:\S+ )*(?:chot|xac nhan|dong y|de sau|xep lich|tao phuong an|luu nhap)'
    r' (?:\S+ )*duoc(?! roi\b) ',
  );

  static const _questionParticles = {'hả', 'hở', 'nhỉ', 'ư', 'ha'};

  /// Bỏ các cụm như "bây giờ" và "sẵn sàng" trước khi tìm dấu hiệu đổi lịch.
  static final _nonChangePhrases =
      RegExp(r'\b(?:bao gio|bay gio|buoc nao|san sang)\b');
  static final _digit = RegExp(r'\d');

  static const _trailingFillers = {
    'ban',
    'nhe',
    'nha',
    'oi',
    'voi',
    'minh',
    'em',
    'anh',
    'chi',
    'di',
    'vay',
    'the',
    'cau',
    'ad',
    'bro',
    'melbel',
    'moi nguoi',
    'ạ',
  };
  static final _trailingFillerPattern =
      RegExp('(?: (?:${_trailingFillers.join('|')}))+\$');

  /// Từ cuối câu biến câu thành câu hỏi (đã bỏ dấu): à, hả, không, chưa, k…
  static const _questionTail = {
    'a',
    'à',
    'nhi',
    'sao',
    'chu',
    'khong',
    'ko',
    'k',
    'hk',
    'hong',
    'khum',
    'chua',
    'phai khong',
    'duoc khong',
    'duoc ko',
    'duoc k',
    'khong vay',
    'the nao',
  };

  /// Vế điều kiện/đối lập → câu có yêu cầu kèm theo, không phải đồng ý trọn.
  static const _contrast = [
    'nhung',
    'nhung ma',
    'tru',
    'ngoai tru',
    'chi tru',
    'rieng',
    'chi co dieu',
    'neu',
    'tuy nhien',
    'mien la',
    'voi dieu kien',
    'voi mot dieu kien',
    'trong truong hop',
    'truong hop',
    'gia su',
    'chi khi',
  ];

  /// "Dung" viết không dấu có thể cách hành động nhiều từ. "Đúng rồi",
  /// "thôi chốt đi" và "thôi để sau đi" vẫn là chỉ dẫn rõ ràng.
  static final _negatedAction = RegExp(
    r' (?:dung(?! roi\b)(?: \S+)*|'
    r'thoi(?! (?:chot(?: luon)?|de sau) (?:di|nha|nhe) )(?: \S+){0,3}) '
    '(?:${_intentPhrases.where((phrase) => phrase.length > 2).join('|')}) ',
  );

  static final _dismissiveRefusal = RegExp(
    r' (?:(?:da|dạ|vang|u|uh|um|ok|oke|okay|oki|duoc|on) thoi|'
    r'thoi (?:da|dạ|vang|u|uh|um|ok|oke|okay|oki|duoc|on)) ',
  );
  static final _allowedLeadingThoi = RegExp(
    r' thoi (?:chot(?: luon)?|de sau) (?:di|nha|nhe) ',
  );

  static const _hesitation = [
    'de minh xem',
    'can nhac',
    'xem da',
    'suy nghi',
    'chờ',
    'chờ đã',
    'đợi đã',
    'doi đã',
    'chờ chút',
    'cho chut',
    'đợi chút',
    'doi chut',
  ];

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
    'xep lich luon',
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
    'mai tinh',
    'toi tinh',
    'luu nhap',
    'luu ban nhap',
  ];

  static const _negations = [
    'khong',
    'chua',
    'khoan',
    'ko',
    'k on',
    'hong',
    'khoi',
    'đừng',
    'chớ',
    'dau co',
    'gi ma',
    'lam gi co',
    'ai bao',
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
    'đúng roi',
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
    'vang',
    'da',
    'dạ',
    'oki',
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

  static final _wordPattern = RegExp('[a-z0-9${_plain.keys.join()}]+');
  static final _intentWordPattern =
      RegExp(r'[\p{L}\p{M}\p{N}]+', unicode: true);

  // Giữ những dấu quyết định ý định: "ạ" lịch sự, "à" là câu hỏi, còn
  // "đúng"/"đừng" và "dạ"/"đã"/"chờ" trái ý dù cùng bỏ dấu.
  static const _intentWordsWithAccents = {
    'ạ',
    'à',
    'hả',
    'hở',
    'nhỉ',
    'ư',
    'đúng',
    'đừng',
    'chớ',
    'đã',
    'dạ',
    'chờ',
  };

  static String _fold(String input, {bool keepIntentAccents = false}) =>
      (keepIntentAccents ? _intentWordPattern : _wordPattern)
          .allMatches(input.toLowerCase())
          .map((match) {
        final word = match[0]!;
        if (keepIntentAccents && _intentWordsWithAccents.contains(word)) {
          return word;
        }
        return word.split('').map((char) => _plain[char] ?? char).join();
      }).join(' ');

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
