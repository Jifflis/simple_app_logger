import 'dart:convert';

import 'package:http/http.dart' as http;

enum LogDeliveryResponseKind {
  success,
  retryable,
  authenticationRequired,
  permanentlyRejected,
  rateLimited,
  dailyLimit,
}

class LogDeliveryResponse {
  const LogDeliveryResponse({required this.kind, this.retryAt, this.usageDate});

  final LogDeliveryResponseKind kind;
  final DateTime? retryAt;
  final String? usageDate;

  static LogDeliveryResponse classify(
    http.Response response, {
    required DateTime now,
  }) {
    if (response.statusCode >= 200 && response.statusCode < 300) {
      return const LogDeliveryResponse(kind: LogDeliveryResponseKind.success);
    }

    if (response.statusCode == 400 || response.statusCode == 413) {
      return const LogDeliveryResponse(
        kind: LogDeliveryResponseKind.permanentlyRejected,
      );
    }

    if (response.statusCode == 401 || response.statusCode == 403) {
      return const LogDeliveryResponse(
        kind: LogDeliveryResponseKind.authenticationRequired,
      );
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
      usageDate: isDailyLimit ? _usageDate(body?['usage_date']) : null,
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

  static String? _usageDate(Object? value) {
    if (value is! String || !RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(value)) {
      return null;
    }
    final parsed = DateTime.tryParse('${value}T00:00:00Z');
    if (parsed == null || parsed.toIso8601String().substring(0, 10) != value) {
      return null;
    }
    return value;
  }
}
