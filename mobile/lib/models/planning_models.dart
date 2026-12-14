typedef JsonMap = Map<String, dynamic>;

/// Identity of one explicitly adopted Calendar suggestion. Dates are UTC so
/// that a +07:00 suggestion matches the same interval read back with Z.
typedef CalendarSelection = ({
  String connectionId,
  String sourceKey,
  DateTime start,
  DateTime end,
});

CalendarSelection? parseCalendarSelection(Object? raw) {
  if (raw is! JsonMap) return null;
  final id = raw['connection_id'];
  final key = raw['read_source_key'];
  final start = DateTime.tryParse(raw['start_at'].toString());
  final end = DateTime.tryParse(raw['end_at'].toString());
  if (id is! String ||
      id.isEmpty ||
      key is! String ||
      !RegExp(r'^[0-9a-f]{64}$').hasMatch(key) ||
      start == null ||
      !start.isUtc ||
      end == null ||
      !end.isUtc ||
      !end.isAfter(start)) {
    return null;
  }
  return (connectionId: id, sourceKey: key, start: start, end: end);
}

extension CalendarSelectionJson on CalendarSelection {
  JsonMap toJson() => {
        'connection_id': connectionId,
        'read_source_key': sourceKey,
        'start_at': start.toUtc().toIso8601String(),
        'end_at': end.toUtc().toIso8601String(),
      };
}

class PlanningDraftModel {
  const PlanningDraftModel({
    required this.draftId,
    required this.stage,
    required this.summary,
    required this.summaryRevision,
    required this.planningInputRevision,
    required this.inputSource,
    this.rawInput,
    this.summaryConfirmedRevision,
    this.userStepProposal,
    this.candidateRef,
    this.sourceThoughtId,
    this.confirmedTaskId,
    this.clientDraftId = '',
    this.calendarSelections = const [],
    this.availabilityReviews = const {},
  });

  final String draftId;
  final String clientDraftId;
  final List<CalendarSelection> calendarSelections;
  final Map<CalendarSelection, String> availabilityReviews;
  final String stage;
  final JsonMap summary;
  final int summaryRevision;
  final int planningInputRevision;
  final String inputSource;
  final String? rawInput;
  final int? summaryConfirmedRevision;
  final String? userStepProposal;
  final JsonMap? candidateRef;
  final String? sourceThoughtId;
  final String? confirmedTaskId;

  bool get canPlan => summary['can_plan'] == true;
  String get title => summary['title'] as String? ?? '';
  String get scope => summary['scope'] as String? ?? '';
  List<JsonMap> get clarificationIssues =>
      (summary['clarification_issues'] as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .toList(growable: false);

  factory PlanningDraftModel.fromJson(JsonMap json) => PlanningDraftModel(
        draftId: json['draft_id'] as String,
        clientDraftId: json['client_draft_id'] as String? ?? '',
        calendarSelections: [
          for (final entry in json['calendar_selections'] as List? ?? const [])
            if (parseCalendarSelection(entry) case final selection?) selection,
        ],
        availabilityReviews: {
          for (final review
              in (json['availability_reviews'] as List? ?? const [])
                  .whereType<JsonMap>())
            if (parseCalendarSelection(review['selection'])
                case final selection?)
              selection: review['status'].toString(),
        },
        stage: json['stage'] as String,
        summary: Map<String, dynamic>.from(
          json['summary'] as Map<String, dynamic>? ?? const {},
        ),
        summaryRevision: json['summary_revision'] as int? ?? 0,
        planningInputRevision: json['planning_input_revision'] as int? ?? 0,
        inputSource: json['input_source'] as String? ?? 'text',
        rawInput: json['raw_input'] as String?,
        summaryConfirmedRevision: json['summary_confirmed_revision'] as int?,
        userStepProposal: json['user_step_proposal'] as String?,
        candidateRef: json['candidate_ref'] as JsonMap?,
        sourceThoughtId: json['source_thought_id'] as String?,
        confirmedTaskId: json['confirmed_task_id'] as String?,
      );
}

class PlanCandidateModel {
  const PlanCandidateModel({required this.raw});

  final JsonMap raw;
  String get candidateId => raw['candidate_id'] as String;
  String get draftId => raw['draft_id'] as String;
  int get reviewRevision => raw['review_revision'] as int;
  int get sourceSummaryRevision => raw['source_summary_revision'] as int;
  int get sourcePlanningInputRevision =>
      raw['source_planning_input_revision'] as int;
  bool get stale => raw['stale'] as bool? ?? true;
  JsonMap get feasibility =>
      Map<String, dynamic>.from(raw['feasibility'] as Map<String, dynamic>);
  String get feasibilityStatus => feasibility['status'] as String? ?? 'unknown';
  bool get isFeasible {
    final result = feasibility;
    if (stale ||
        result['status'] != 'feasible' ||
        result['fully_scheduled'] == false ||
        (result['deficit_seconds'] as num? ?? 0) > 0 ||
        (result['unscheduled_seconds'] as num? ?? 0) > 0 ||
        (result['unscheduled_step_keys'] as List? ?? const []).isNotEmpty) {
      return false;
    }
    // Phương án cũ có thể chỉ duyệt phần đã xếp. Với hợp đồng mới,
    // mọi bước phải có phiên trước khi thông báo đã đủ giờ.
    final keys = sessions.map((s) => s['client_step_key']).toSet();
    return keys.isNotEmpty &&
        (isPartiallyDecomposed ||
            result['fully_scheduled'] == null ||
            steps.every((s) => keys.contains(s['client_step_key'])));
  }

  bool get canConfirmFullPlan {
    if (!isFeasible || isPartiallyDecomposed) return false;
    final keys = sessions.map((s) => s['client_step_key']).toSet();
    return steps.isNotEmpty &&
        steps.every((step) => keys.contains(step['client_step_key']));
  }

  String? get unexpandedScope => raw['unexpanded_scope'] as String?;
  bool get isPartiallyDecomposed =>
      raw['decomposition_state'] == 'partial' ||
      (unexpandedScope?.trim().isNotEmpty ?? false);
  List<JsonMap> get steps => _maps(raw['steps']);
  List<JsonMap> get sessions => _maps(raw['sessions']);
  List<JsonMap> get planningParts => _maps(raw['planning_parts']);
  JsonMap get sourceRevisions => Map<String, dynamic>.from(
      raw['source_revisions'] as Map<String, dynamic>);

  factory PlanCandidateModel.fromJson(JsonMap json) =>
      PlanCandidateModel(raw: Map<String, dynamic>.from(json));

  static List<JsonMap> _maps(Object? value) =>
      (value as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(Map<String, dynamic>.from)
          .toList(growable: false);
}

class AvailabilityModel {
  const AvailabilityModel({
    required this.availabilityId,
    required this.revision,
    required this.timezone,
    required this.raw,
  });

  final String availabilityId;
  final int revision;
  final String timezone;
  final JsonMap raw;

  factory AvailabilityModel.fromJson(JsonMap json) => AvailabilityModel(
        availabilityId: json['availability_id'] as String,
        revision: json['revision'] as int,
        timezone: json['timezone'] as String,
        raw: Map<String, dynamic>.from(json),
      );

  JsonMap get reference => {
        'availability_id': availabilityId,
        'revision': revision,
      };
}
