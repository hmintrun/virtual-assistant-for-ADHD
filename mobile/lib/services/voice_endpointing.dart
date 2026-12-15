import 'dart:math' as math;

/// Mốc thời gian dùng chung cho mọi nút mic trong app (#142).
///
/// Người ADHD-I hay ngừng 2–3 giây để nghĩ, nên chỉ tự dừng khi đã im
/// [kVoiceSilenceTimeout] SAU KHI đã nói. Bấm mic mà chưa nói gì thì chờ lâu
/// hơn ([kVoiceNoSpeechTimeout]) để còn kịp nghĩ câu đầu tiên.
const Duration kVoiceSilenceTimeout = Duration(seconds: 4);
const Duration kVoiceNoSpeechTimeout = Duration(seconds: 7);

/// Bật mic (khởi tạo nhận diện / bộ thu) quá mức này thì coi như treo: thoát
/// trạng thái "Đang nghe…" để người dùng bấm lại hoặc gõ phím.
const Duration kVoiceStartTimeout = Duration(seconds: 5);

/// Lần đầu dùng, Android hiện hộp thoại xin quyền micro trong lúc khởi tạo:
/// chờ người dùng đọc và bấm, không coi là treo.
const Duration kVoicePermissionPromptTimeout = Duration(seconds: 30);

/// Nhận ra lúc người dùng ngừng nói dựa trên âm lượng micro (dBFS).
///
/// Dùng chung cho mọi bộ thu âm (ghi âm UF1, check-in, Hỏi lịch, Hộp suy nghĩ,
/// Cất suy nghĩ trong phiên).
///
/// - Ngưỡng im lặng không cố định: micro điện thoại thường đo tiếng nền
///   khoảng -40…-35 dB, nên ngưỡng -45 dB cố định không bao giờ "im". Ngưỡng
///   im lặng nâng theo giọng to nhất đã nghe (thấp hơn 15 dB), trong khoảng
///   -45…-30 dB, có thể tăng trong phòng ồn.
/// - Chỉ tính là đã nói khi có ít nhất 2 mẫu to hơn tiếng nền trong 1 giây,
///   để một tiếng động lẻ (cộc, gõ bàn) không bị tính là giọng nói.
/// - [onSample] trả `true` khi nên dừng: im [silenceTimeout] sau khi đã nói,
///   hoặc chưa nói gì sau [noSpeechTimeout] (nếu có). Nơi gọi đọc
///   [hasDetectedSpeech] để biết nên lưu bản thu hay bỏ.
class SilenceEndpointTracker {
  SilenceEndpointTracker({
    this.silenceTimeout = kVoiceSilenceTimeout,
    this.noSpeechTimeout,
  });

  final Duration silenceTimeout;
  final Duration? noSpeechTimeout;

  static const double speechThresholdDb = -40;
  static const double minSilenceDb = -45;
  static const double maxSilenceDb = -30;
  static const double dropFromPeakDb = 15;

  /// Giọng nói phải to hơn tiếng nền ít nhất chừng này…
  static const double aboveNoiseDb = 10;

  /// …và có ít nhất 2 mẫu như vậy trong cửa sổ này (mẫu cách nhau ~200ms).
  /// Không đòi liên tục: lọc ồn làm khoảng giữa các từ tụt xuống -60…-80 dB.
  static const Duration speechWindow = Duration(seconds: 1);

  bool _heardSpeech = false;
  bool _hasNonZeroSample = false;
  DateTime? _firstSampleAt;
  double _peakDb = -160;
  double? _noiseDb;
  final List<DateTime> _loudAt = [];
  double _candidatePeakDb = -160;
  DateTime? _silenceStartedAt;

  bool get hasDetectedSpeech => _heardSpeech;

  /// Đã nhận ít nhất một mẫu âm lượng thật sự (loại trường hợp micro luôn trả 0.0 dB).
  bool get hasSamples => _firstSampleAt != null && _hasNonZeroSample;

  void reset() {
    _heardSpeech = false;
    _hasNonZeroSample = false;
    _firstSampleAt = null;
    _peakDb = -160;
    _noiseDb = null;
    _loudAt.clear();
    _candidatePeakDb = -160;
    _silenceStartedAt = null;
  }

  double get _speechGateDb {
    final noise = _noiseDb;
    if (noise == null) return speechThresholdDb;
    final gate = noise + aboveNoiseDb;
    return gate > speechThresholdDb ? gate : speechThresholdDb;
  }

  bool onSample(double db, DateTime timestamp) {
    if (db.isNaN || db == double.infinity) return false;
    // Lọc ồn làm khoảng lặng thành im tuyệt đối: micro báo -Infinity. Đó là
    // im lặng thật, phải được đếm, nếu không phòng yên tĩnh sẽ không tự dừng.
    final isNegInf = db == double.negativeInfinity;
    if (isNegInf) db = -160;
    // Một số máy gửi nhiều mẫu 0 xen giữa các frame thực lúc khởi tạo.
    // Không để hai mẫu trống đó được tính là hai âm tiết.
    if (db >= 0.0 && !_heardSpeech) return false;
    if (db > 0.0) db = 0.0;
    _hasNonZeroSample = true;

    if (!_heardSpeech) {
      final firstAt = _firstSampleAt ??= timestamp;
      final limit = noSpeechTimeout;
      final noSpeechExpired =
          limit != null && timestamp.difference(firstAt) >= limit;
      if (_noiseDb == null) {
        // Bỏ qua 0.0 dB hoặc mẫu chưa khởi tạo (-160..-120 dB) của record_android
        // trước khi đọc frame PCM thật đầu tiên (giữ nguyên -Infinity vì đó là lọc ồn im lặng).
        if (isNegInf || db > -120.0) {
          _noiseDb = db;
        }
        // Nếu máy tiếp tục trả mức sàn, vẫn dừng khi hết thời gian chờ nói.
        return noSpeechExpired;
      }
      _loudAt.removeWhere((t) => timestamp.difference(t) > speechWindow);
      if (_loudAt.isEmpty) _candidatePeakDb = -160;
      // Chỉ coi là biến thiên giọng nói khi âm lượng VƯỢT LÊN trên tiếng nền;
      // phòng đột ngột dịu xuống (ví dụ -22 -> -26 dB) phải hạ _noiseDb, không bật nói.
      // Dao động trong 2 dB vẫn có thể là quạt ở phòng ồn.
      final strongVariation = db >= maxSilenceDb && db > _noiseDb! + 2;
      if (db >= _speechGateDb || strongVariation) {
        _loudAt.add(timestamp);
        if (db > _candidatePeakDb) _candidatePeakDb = db;
        if (_loudAt.length >= 2) {
          _heardSpeech = true;
          _peakDb = _candidatePeakDb;
          return false;
        }
      } else {
        // Ước lượng tiếng nền từ các mẫu không phải giọng nói.
        final noise = _noiseDb!;
        _noiseDb = noise * 0.8 + db * 0.2;
      }
      return noSpeechExpired;
    }

    if (db > _peakDb) _peakDb = db;
    // Tránh bước nhảy ngay tại -30 dB khiến quạt dao động 1–2 dB liên tục
    // đặt lại đồng hồ im lặng.
    final adaptiveCeil = ((_noiseDb ?? minSilenceDb) + 3.0)
        .clamp(maxSilenceDb, -15.0);
    // Giữ ngưỡng im lặng cao hơn tiếng nền phòng 3 dB (nhưng tối đa kém đỉnh 5 dB)
    // để người nói nhỏ trong phòng -38 dB hay phòng ồn -26 dB vẫn tự dừng sau 4s.
    final floorBased = _noiseDb == null
        ? minSilenceDb
        : math.min(_noiseDb! + 3.0, _peakDb - 5.0);
    final silenceDb =
        math.max(_peakDb - dropFromPeakDb, floorBased).clamp(minSilenceDb, adaptiveCeil);
    if (db <= silenceDb) {
      _silenceStartedAt ??= timestamp;
      return timestamp.difference(_silenceStartedAt!) >= silenceTimeout;
    }
    _silenceStartedAt = null;
    return false;
  }
}
