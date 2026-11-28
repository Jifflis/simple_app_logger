import 'package:flutter_test/flutter_test.dart';
import 'package:simple_app_logger/service/dead_letter_summary.dart';

void main() {
  test('stores only event ID, safe reason, and rejection time', () {
    final summaries = DeadLetterSummary.record(
      storedSummaries: null,
      log: {
        'id': 'event-1',
        'message': 'private log message',
        'instance_id': 'private-installation',
      },
      reason: 'validation_rejected',
      rejectedAt: DateTime.utc(2026, 11, 28, 12),
    );

    expect(summaries.single, {
      'event_id': 'event-1',
      'reason': 'validation_rejected',
      'rejected_at': '2026-11-28T12:00:00.000Z',
    });
    expect(summaries.single.containsKey('message'), isFalse);
    expect(summaries.single.containsKey('instance_id'), isFalse);
  });

  test('keeps only the newest bounded summaries', () {
    Object? stored;
    for (var index = 0; index < DeadLetterSummary.maxSummaries + 3; index++) {
      stored = DeadLetterSummary.record(
        storedSummaries: stored,
        log: {'id': 'event-$index'},
        reason: 'validation_rejected',
        rejectedAt: DateTime.utc(2026, 11, 28, 12, index),
      );
    }

    final summaries = stored! as List<Map<String, dynamic>>;
    expect(summaries, hasLength(DeadLetterSummary.maxSummaries));
    expect(summaries.first['event_id'], 'event-3');
    expect(
      summaries.last['event_id'],
      'event-${DeadLetterSummary.maxSummaries + 2}',
    );
  });

  test('sanitizes existing records before retaining them', () {
    final summaries = DeadLetterSummary.record(
      storedSummaries: [
        {
          'event_id': 'event-old',
          'reason': 'validation_rejected',
          'rejected_at': '2026-11-28T10:00:00.000Z',
          'message': 'must not survive',
        },
      ],
      log: {'id': 'event-new'},
      reason: 'payload_too_large',
      rejectedAt: DateTime.utc(2026, 11, 28, 11),
    );

    expect(summaries, hasLength(2));
    expect(summaries.first.containsKey('message'), isFalse);
  });

  test('retrying the same rejected event is idempotent', () {
    final first = DeadLetterSummary.record(
      storedSummaries: null,
      log: {'id': 'event-1'},
      reason: 'validation_rejected',
      rejectedAt: DateTime.utc(2026, 11, 28, 10),
    );
    final retried = DeadLetterSummary.record(
      storedSummaries: first,
      log: {'id': 'event-1'},
      reason: 'validation_rejected',
      rejectedAt: DateTime.utc(2026, 11, 28, 11),
    );

    expect(retried, hasLength(1));
    expect(retried.single['rejected_at'], '2026-11-28T11:00:00.000Z');
  });
}
