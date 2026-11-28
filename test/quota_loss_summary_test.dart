import 'package:flutter_test/flutter_test.dart';
import 'package:simple_app_logger/service/quota_loss_summary.dart';

void main() {
  test('creates a privacy-safe cumulative summary for one quota pause', () {
    final first = QuotaLossSummary.recordEviction(
      storedSummaries: null,
      pauseId: 'pause-1',
      usageDate: '2026-11-28',
      occurredAt: DateTime.utc(2026, 11, 28, 10),
    );
    final second = QuotaLossSummary.recordEviction(
      storedSummaries: first,
      pauseId: 'pause-1',
      usageDate: '2026-11-28',
      occurredAt: DateTime.utc(2026, 11, 28, 11),
    );

    expect(second, hasLength(1));
    expect(second.single, {
      'pause_id': 'pause-1',
      'usage_date': '2026-11-28',
      'dropped_logs': 2,
      'first_dropped_at': '2026-11-28T10:00:00.000Z',
      'last_dropped_at': '2026-11-28T11:00:00.000Z',
    });
  });

  test('keeps separate pauses and bounds pending summaries', () {
    Object? stored;
    for (var day = 1; day <= 9; day++) {
      stored = QuotaLossSummary.recordEviction(
        storedSummaries: stored,
        pauseId: 'pause-$day',
        usageDate: '2026-11-${day.toString().padLeft(2, '0')}',
        occurredAt: DateTime.utc(2026, 11, day),
      );
    }

    final summaries = stored! as List<Map<String, dynamic>>;
    expect(summaries, hasLength(QuotaLossSummary.maxPendingSummaries));
    expect(summaries.first['pause_id'], 'pause-3');
    expect(summaries.last['pause_id'], 'pause-9');
  });

  test('discards malformed stored values without retaining payload data', () {
    final summaries = QuotaLossSummary.recordEviction(
      storedSummaries: [
        {
          'pause_id': 'pause-safe',
          'usage_date': '2026-11-28',
          'dropped_logs': 1,
          'message': 'secret log payload',
        },
        'invalid',
      ],
      pauseId: 'pause-safe',
      usageDate: '2026-11-28',
      occurredAt: DateTime.utc(2026, 11, 28),
    );

    expect(summaries, hasLength(1));
    expect(summaries.single.containsKey('message'), isFalse);
    expect(summaries.single['dropped_logs'], 2);
  });

  test('acknowledges only a count that has not increased during reporting', () {
    final pending = [
      {
        'pause_id': 'pause-1',
        'usage_date': '2026-11-28',
        'dropped_logs': 4,
        'first_dropped_at': '2026-11-28T10:00:00.000Z',
        'last_dropped_at': '2026-11-28T11:00:00.000Z',
      },
    ];

    final staleAcknowledgement = QuotaLossSummary.acknowledge(
      storedSummaries: pending,
      pauseId: 'pause-1',
      droppedLogs: 3,
    );
    final currentAcknowledgement = QuotaLossSummary.acknowledge(
      storedSummaries: pending,
      pauseId: 'pause-1',
      droppedLogs: 4,
    );

    expect(staleAcknowledgement, hasLength(1));
    expect(currentAcknowledgement, isEmpty);
  });
}
