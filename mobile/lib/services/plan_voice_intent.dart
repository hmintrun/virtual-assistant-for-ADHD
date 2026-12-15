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
    final preStripTarget = padded.replaceAll(_nonChangePhrases, ' ');
    final hasChange = hasIn(changeTarget, _changeWords) ||
        hasIn(preStripTarget, _recreatePlanPhrases) ||
        _digit.hasMatch(changeTarget);

    // Không gửi “đừng xoá bước một” như lệnh sửa. Vẫn giữ câu có yêu cầu
    // độc lập (“đừng xoá bước một, chỉ đổi tên bước hai”) và dấu ngắt trước
    // động từ (“không được, dời sang chiều” khác “không được dời sang chiều”).
    if (_prohibitedEdit.hasMatch(padded)) {
      final clauses = transcript.split(RegExp(r'[,;.!…]')).map(
          (clause) => ' ${_fold(clause, keepIntentAccents: true)} ');
      if (!clauses.any((clause) =>
          _editVerb.allMatches(clause).length >
          _prohibitedEdit.allMatches(clause).length)) {
        return PlanVoiceIntent.needsDetail;
      }
    }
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
    if (has(_hesitation)) return PlanVoiceIntent.unclear;
    if (hasChange && words.length >= 2) return PlanVoiceIntent.adjust;
    if (has(_negations) ||
        _negatedAction.hasMatch(padded) ||
        _dismissiveRefusal.hasMatch(padded) ||
        text == 'thoi') {
      return PlanVoiceIntent.needsDetail;
    }
    final later = has(_later);
    final sanitizedForConfirm = padded.replaceAll(_nonConfirmCompounds, ' ');
    final proceed = hasIn(sanitizedForConfirm, _proceed);
    final strongConfirm = hasIn(sanitizedForConfirm, _confirm);
    final weakConfirm = hasIn(sanitizedForConfirm, _weakConfirm);
    if (later || proceed || strongConfirm || weakConfirm) {
      // Không biến “chuẩn bị chốt” thành “chốt” sau khi lọc cụm từ.
      // Phân biệt hai lệnh trái ý với câu hẹn “lát nữa mình chốt”.
      if (sanitizedForConfirm != padded ||
          (later && has(_commitActions) && !_deferredCommit.hasMatch(padded))) {
        return PlanVoiceIntent.unclear;
      }
      final hasPrimaryAction = later || proceed || strongConfirm;
      var glue = hasPrimaryAction
          ? sanitizedForConfirm.replaceAll(_intentPhrasePattern, ' ')
          : sanitizedForConfirm.replaceAll(_weakConfirmPattern, ' ');
      glue = glue.replaceAll(' bay gio ', ' ');
      if (_allowedLeadingThoi.hasMatch(padded)) {
        glue = glue.replaceFirst(' thoi ', ' ');
      }
      glue = glue.trim();
      final allowedGlue = later
          ? _laterGlue
          : (hasPrimaryAction ? _confirmGlue : _weakConfirmGlue);
      final onlyGlue = glue.split(' ').where((word) => word.isNotEmpty).every(
            (word) =>
                allowedGlue.contains(word) ||
                (hasPrimaryAction && word == 'ma' && words.last == 'ma') ||
                (hasPrimaryAction &&
                    word == 'co' &&
                    hasIn(sanitizedForConfirm, const ['duoc roi'])),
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
  static final _weakConfirmPattern =
      RegExp(' (?:${_weakConfirm.join('|')})(?= )');
  static final _nonConfirmCompounds =
      RegExp(r'\b(?:tot nghiep|tot hon|tot nhat|chuan bi)\b');
  static const _commitActions = ['chot', 'xac nhan', 'duyet', ..._proceed];
  static final _deferredCommit = RegExp(
    r' (?:lat nua|chut nua|de mai|de sau) (?:minh|toi|em|to) (?:chot|xac nhan|duyet) ',
  );
  static const _editVerbs =
      'xoa|doi|gop|tach|them|bo|bot|sua|chinh|chuyen|lui|tang|giam|xep lai';
  static final _editVerb = RegExp(' (?:$_editVerbs)(?= )');
  static final _prohibitedEdit = RegExp(
    ' (?:đừng|chớ|khoan|khong|khoi|chua)(?: (?:co|voi|duoc|can|nen|muon|hang))* '
    '(?:$_editVerbs)(?= )',
  );

  /// Từ đệm, xưng hô và đối tượng trong lệnh như "chốt kế hoạch này giúp mình".
  static const _weakConfirmGlue = {
    ..._trailingFillers,
    'mọi',
  };

  static const _confirmGlue = {
    ..._trailingFillers,
    'mọi',
    'dạ',
    'da',
    'vâng',
    'vang',
    'ừ',
    'u',
    'uh',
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
    if (raw.contains('?') || raw.contains('？')) return true;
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
  static const _questionStarts = {'lieu', 'sao'};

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
    'bạn',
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
    'mọi nguoi',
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
    r'thoi(?! (?:chot(?: luon)?|de sau|de mai|lat nua) (?:di|nha|nhe) )(?: \S+){0,3}) '
    '(?:${_intentPhrases.where((phrase) => phrase.length > 2).join('|')}) ',
  );

  static final _dismissiveRefusal = RegExp(
    r' (?:(?:da|dạ|vang|vâng|u|ừ|ừm|uh|um|ok|oke|okay|oki|duoc|on|ổn) thoi|'
    r'thoi (?:da|dạ|vang|vâng|u|ừ|ừm|uh|um|ok|oke|okay|oki|duoc|on|ổn)) ',
  );
  static final _allowedLeadingThoi = RegExp(
    r' thoi (?:chot(?: luon)?|de sau|de mai|lat nua) (?:di|nha|nhe) ',
  );

  static const _hesitation = [
    'de minh xem',
    'can nhac',
    'xem da',
    'suy nghi',
    'ừm',
    'chờ',
    'chờ đã',
    'chờ mình đã',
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
      r'(?:^|[\s,.;:])(?:phạm vi|pham vi)(?=[\s:\-])\s*(.+)',
      caseSensitive: false,
      unicode: true,
    ).firstMatch(transcript);
    if (match == null) return null;
    var value = match.group(1)!.trim();
    // Dấu phân cách ngay sau "phạm vi" mở đầu giá trị nguyên văn.
    // Chỉ bỏ "thành/thanh/con" khi có ngữ cảnh chuyển đổi, tránh cắt
    // mất từ đầu trong "thành phố", "thanh toán" hoặc "con trỏ".
    if (RegExp(r'^[:\-]').hasMatch(value)) {
      value = value.substring(1).trimLeft();
    } else {
      final edit = RegExp(
        r'(?:^|\s)(?:đổi|doi|sửa|sua|chuyển|chuyen|cập nhật|cap nhat|điều chỉnh|dieu chinh)(?: lại| lai)?$',
        caseSensitive: false,
      ).hasMatch(transcript.substring(0, match.start).trim());
      final connector = RegExp(
        r'^(lại là|lai la|là|la|gồm|gom|sang|còn|con|thành|thanh)(?=[\s:\-]|$)\s*([:\-]?)\s*',
        caseSensitive: false,
      ).firstMatch(value);
      if (connector != null) {
        final word = connector.group(1)!.toLowerCase();
        final rest = value.substring(connector.end);
        final quantity = RegExp(
          r'^(?:\d|(?:một|hai|ba|bốn|năm|sáu|bảy|tám|chín|mười)(?:\s|$))',
          caseSensitive: false,
        ).hasMatch(rest);
        final isCompound = RegExp(
          r'^(?:thành (?:phố|phần|tích|viên|công|thạo|ngữ)|thanh (?:toán|niên|tra|khoản|âm|phố|phần))(?=\s|$)',
          caseSensitive: false,
        ).hasMatch(value);
        if (!const {'thành', 'thanh', 'con'}.contains(word) ||
            connector.group(2)!.isNotEmpty ||
            quantity ||
            (edit && word != 'con' && !isCompound)) {
          value = rest;
        }
      }
    }
    final stop = RegExp(
      r'(?:^|[\s,.;]+)(?:hạn chót|han chot|hạn|deadline|giờ rảnh|gio ranh|rảnh|ranh|giới hạn|gioi han)(?=\s|[,.;]|$)',
      caseSensitive: false,
      unicode: true,
    ).firstMatch(value);
    if (stop != null) value = value.substring(0, stop.start);
    value = value.replaceAll(RegExp(r'[\s,.;]+$'), '').trim();
    return value.isEmpty ? null : value;
  }

  /// Câu đổi hạn chót / giờ rảnh / làm sớm-muộn hơn: thuộc bản tóm tắt UF1
  /// (không sửa được bằng lệnh sửa bước UF2) → sửa tóm tắt rồi xếp lại.
  static bool touchesDraft(String transcript) {
    final padded = ' ${_fold(transcript, keepIntentAccents: true)} ';
    return _draftWords.any((phrase) => padded.contains(' $phrase '));
  }

  static const _draftWords = [
    'hạn',
    'hạn chot',
    'han chot',
    'hạn chót',
    'han chót',
    'deadline',
    'gia hạn',
    'gia han',
    'noi hạn',
    'noi han',
    'doi hạn',
    'doi han',
    'lui hạn',
    'lui han',
    'sua hạn',
    'sua han',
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
    'luu bản nhap',
  ];

  static const _negations = [
    'khong',
    'chua',
    'khoan',
    'ko',
    'k on',
    'k ổn',
    'hong',
    'khoi',
    'đừng',
    'chớ',
    'dau co',
    'gi ma',
    'lam gi co',
    'ai bao',
  ];

  static const _weakConfirm = [
    'dạ',
    'da',
    'vâng',
    'vang',
    'ừ',
    'u',
    'uh',
  ];

  static const _recreatePlanPhrases = [
    'phuong an mới',
    'phuong an khac',
    'cach khac',
  ];

  static const _confirm = [
    'ok',
    'oke',
    'okay',
    'okela',
    'on',
    'on roi',
    'ổn',
    'ổn roi',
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
    'um',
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
    'pham vi',
    'tieu de',
    'ten viec',
    'ten cong viec',
    'hạn',
    'han chot',
    'hạn chot',
    'hạn chót',
    'han chót',
    'deadline',
    'gio ranh',
    'ranh',
    'phuong an mới',
    'phuong an khac',
    'cach khac',
    'hạ',
    'tang',
    'giam',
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
    'ổn',
    'ồn',
    'ôn',
    'dừng',
    'dùng',
    'đợi',
    'ừ',
    'ứ',
    'ừm',
    'vâng',
    'vắng',
    'vàng',
    'mới',
    'mọi',
    'bản',
    'bạn',
    'đà',
    'hạ',
    'hạn',
    'hẳn',
    'chót',
    'dược',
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
