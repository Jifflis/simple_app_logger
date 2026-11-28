class QuotaLossSummary {
  QuotaLossSummary._();

  static const int maxPendingSummaries = 7;

  static List<Map<String, dynamic>> recordEviction({
    required Object? storedSummaries,
    required String pauseId,
    required String usageDate,
    required DateTime occurredAt,
    int maxSummaries = maxPendingSummaries,
  }) {
    final summaries = _normalize(storedSummaries);
    final index = summaries.indexWhere(
      (summary) => summary['pause_id'] == pauseId,
    );
    final timestamp = occurredAt.toUtc().toIso8601String();

    if (index >= 0) {
      final existing = summaries[index];
      final droppedLogs = existing['dropped_logs'];
      summaries[index] = {
        ...existing,
        'usage_date': usageDate,
        'dropped_logs': (droppedLogs is int ? droppedLogs : 0) + 1,
        'first_dropped_at': existing['first_dropped_at'] ?? timestamp,
        'last_dropped_at': timestamp,
      };
    } else {
      summaries.add({
        'pause_id': pauseId,
        'usage_date': usageDate,
        'dropped_logs': 1,
        'first_dropped_at': timestamp,
        'last_dropped_at': timestamp,
      });
    }

    if (summaries.length > maxSummaries) {
      summaries.removeRange(0, summaries.length - maxSummaries);
    }
    return summaries;
  }

  static List<Map<String, dynamic>> pendingSummaries(Object? stored) =>
      _normalize(stored);

  static List<Map<String, dynamic>> acknowledge({
    required Object? storedSummaries,
    required String pauseId,
    required int droppedLogs,
  }) {
    final summaries = _normalize(storedSummaries);
    summaries.removeWhere((summary) {
      final localCount = summary['dropped_logs'];
      return summary['pause_id'] == pauseId &&
          localCount is int &&
          localCount <= droppedLogs;
    });
    return summaries;
  }

  static List<Map<String, dynamic>> _normalize(Object? stored) {
    if (stored is! List) return [];
    return stored
        .whereType<Map>()
        .map((value) => Map<String, dynamic>.from(value))
        .where(
          (value) =>
              value['pause_id'] is String && value['usage_date'] is String,
        )
        .map(
          (value) => <String, dynamic>{
            'pause_id': value['pause_id'],
            'usage_date': value['usage_date'],
            'dropped_logs': value['dropped_logs'] is int
                ? value['dropped_logs']
                : 0,
            if (value['first_dropped_at'] is String)
              'first_dropped_at': value['first_dropped_at'],
            if (value['last_dropped_at'] is String)
              'last_dropped_at': value['last_dropped_at'],
          },
        )
        .toList(growable: true);
  }
}
