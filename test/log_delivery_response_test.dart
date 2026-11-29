import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:simple_app_logger/service/log_delivery_response.dart';

void main() {
  final now = DateTime.utc(2026, 11, 28, 10);

  test('classifies success without a retry time', () {
    final result = LogDeliveryResponse.classify(
      http.Response('', 202),
      now: now,
    );

    expect(result.kind, LogDeliveryResponseKind.success);
    expect(result.retryAt, isNull);
  });

  test('daily quota response prefers Retry-After and retains its type', () {
    final result = LogDeliveryResponse.classify(
      http.Response(
        jsonEncode({
          'error_code': 'daily_log_limit_exceeded',
          'usage_date': '2026-11-28',
          'resets_at': '2026-11-29T00:00:00Z',
        }),
        429,
        headers: {'retry-after': '90'},
      ),
      now: now,
    );

    expect(result.kind, LogDeliveryResponseKind.dailyLimit);
    expect(result.retryAt, now.add(const Duration(seconds: 90)));
    expect(result.usageDate, '2026-11-28');
  });

  test('daily quota response falls back to the UTC reset timestamp', () {
    final result = LogDeliveryResponse.classify(
      http.Response(
        jsonEncode({
          'error_code': 'daily_log_limit_exceeded',
          'resets_at': '2026-11-29T00:00:00Z',
        }),
        429,
        headers: {'retry-after': 'invalid'},
      ),
      now: now,
    );

    expect(result.kind, LogDeliveryResponseKind.dailyLimit);
    expect(result.retryAt, DateTime.utc(2026, 11, 29));
  });

  test('ordinary rate limit uses response-body retry seconds', () {
    final result = LogDeliveryResponse.classify(
      http.Response(jsonEncode({'retry_after': 15}), 429),
      now: now,
    );

    expect(result.kind, LogDeliveryResponseKind.rateLimited);
    expect(result.retryAt, now.add(const Duration(seconds: 15)));
  });

  test('emergency daily ceiling remains a non-plan rate limit', () {
    final result = LogDeliveryResponse.classify(
      http.Response(
        jsonEncode({
          'error_code': 'emergency_ingestion_limit_exceeded',
          'retry_after': 21600,
        }),
        429,
      ),
      now: now,
    );

    expect(result.kind, LogDeliveryResponseKind.rateLimited);
    expect(result.retryAt, now.add(const Duration(hours: 6)));
    expect(result.usageDate, isNull);
  });

  test('malformed rate limit remains retryable without inventing a reset', () {
    final result = LogDeliveryResponse.classify(
      http.Response('not-json', 429, headers: {'retry-after': '-1'}),
      now: now,
    );

    expect(result.kind, LogDeliveryResponseKind.rateLimited);
    expect(result.retryAt, isNull);
  });

  test('daily quota ignores a malformed usage date', () {
    final result = LogDeliveryResponse.classify(
      http.Response(
        jsonEncode({
          'error_code': 'daily_log_limit_exceeded',
          'usage_date': '2026-02-31',
          'retry_after': 30,
        }),
        429,
      ),
      now: now,
    );

    expect(result.kind, LogDeliveryResponseKind.dailyLimit);
    expect(result.usageDate, isNull);
  });

  test('other failures use the existing retry path', () {
    final result = LogDeliveryResponse.classify(
      http.Response('', 503),
      now: now,
    );

    expect(result.kind, LogDeliveryResponseKind.retryable);
    expect(result.retryAt, isNull);
  });

  test('validation and payload-size failures are permanently rejected', () {
    for (final statusCode in [400, 413]) {
      final result = LogDeliveryResponse.classify(
        http.Response('untrusted response body', statusCode),
        now: now,
      );

      expect(
        result.kind,
        LogDeliveryResponseKind.permanentlyRejected,
        reason: 'status $statusCode',
      );
    }
  });

  test('authentication and scope failures require host attention', () {
    for (final statusCode in [401, 403]) {
      final result = LogDeliveryResponse.classify(
        http.Response('', statusCode),
        now: now,
      );

      expect(
        result.kind,
        LogDeliveryResponseKind.authenticationRequired,
        reason: 'status $statusCode',
      );
    }
  });
}
