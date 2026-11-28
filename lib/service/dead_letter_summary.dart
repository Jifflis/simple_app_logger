class DeadLetterSummary {
  DeadLetterSummary._();

  static const int maxSummaries = 25;

  static List<Map<String, dynamic>> record({
    required Object? storedSummaries,
    required Map<String, dynamic> log,
    required String reason,
    required DateTime rejectedAt,
  }) {
    final summaries = _normalize(storedSummaries);
    final eventId = log['id'];
    final summary = <String, dynamic>{
      if (eventId is String && eventId.isNotEmpty) 'event_id': eventId,
      'reason': reason,
      'rejected_at': rejectedAt.toUtc().toIso8601String(),
    };
    final existingIndex = eventId is String
        ? summaries.indexWhere((value) => value['event_id'] == eventId)
        : -1;
    if (existingIndex >= 0) {
      summaries[existingIndex] = summary;
    } else {
      summaries.add(summary);
    }
    if (summaries.length > maxSummaries) {
      summaries.removeRange(0, summaries.length - maxSummaries);
    }
    return summaries;
  }

  static List<Map<String, dynamic>> _normalize(Object? stored) {
    if (stored is! List) return [];
    return stored
        .whereType<Map>()
        .map((value) {
          final eventId = value['event_id'];
          final reason = value['reason'];
          final rejectedAt = value['rejected_at'];
          return <String, dynamic>{
            if (eventId is String && eventId.isNotEmpty) 'event_id': eventId,
            if (reason is String) 'reason': reason,
            if (rejectedAt is String) 'rejected_at': rejectedAt,
          };
        })
        .where((value) {
          return value['reason'] is String && value['rejected_at'] is String;
        })
        .toList(growable: true);
  }
}
