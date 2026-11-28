import 'dart:convert';

import 'package:http/http.dart' as http;

enum LogDeliveryResponseKind { success, retryable, rateLimited, dailyLimit }

class LogDeliveryResponse {
  const LogDeliveryResponse({required this.kind, this.retryAt});

  final LogDeliveryResponseKind kind;
  final DateTime? retryAt;

  static LogDeliveryResponse classify(
    http.Response response, {
    required DateTime now,
  }) {
    if (response.statusCode >= 200 && response.statusCode < 300) {
      return const LogDeliveryResponse(kind: LogDeliveryResponseKind.success);
    }

    if (response.statusCode != 429) {
      return const LogDeliveryResponse(kind: LogDeliveryResponseKind.retryable);
    }

    final body = _jsonObject(response.body);
    final isDailyLimit = body?['error_code'] == 'daily_log_limit_exceeded';
    final retryAt = _retryAt(response, body, now.toUtc());
    return LogDeliveryResponse(
      kind: isDailyLimit
          ? LogDeliveryResponseKind.dailyLimit
          : LogDeliveryResponseKind.rateLimited,
      retryAt: retryAt,
    );
  }

  static Map<String, dynamic>? _jsonObject(String body) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
    } catch (_) {
      // An unparseable error body remains retryable.
    }
    return null;
  }

  static DateTime? _retryAt(
    http.Response response,
    Map<String, dynamic>? body,
    DateTime now,
  ) {
    final headerSeconds = _positiveSeconds(response.headers['retry-after']);
    if (headerSeconds != null) {
      return now.add(Duration(seconds: headerSeconds));
    }

    final reset = body?['resets_at'];
    if (reset is String) {
      final parsed = DateTime.tryParse(reset)?.toUtc();
      if (parsed != null && parsed.isAfter(now)) return parsed;
    }

    final bodySeconds = _positiveSeconds(body?['retry_after']);
    if (bodySeconds != null) {
      return now.add(Duration(seconds: bodySeconds));
    }
    return null;
  }

  static int? _positiveSeconds(Object? value) {
    final seconds = switch (value) {
      int value => value,
      num value => value.toInt(),
      String value => int.tryParse(value.trim()),
      _ => null,
    };
    return seconds != null && seconds > 0 ? seconds : null;
  }
}
