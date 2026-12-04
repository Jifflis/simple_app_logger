import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:hive_ce/hive.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import '../collections/failed_request.dart';
import 'dead_letter_summary.dart';
import 'api_diagnostics.dart';
import 'installation_auth.dart';
import 'log_delivery_response.dart';
import 'log_delivery_status.dart';
import 'quota_loss_summary.dart';
import '../util/uuid_util.dart';

class HttpUtil {
  static Box<FailedRequest>? _box;
  static Box<dynamic>? _pendingLogsBox;
  static Box<dynamic>? _logDeliveryStateBox;
  static final _pendingOperations = <Future<void>>{};
  static Completer<void>? _stopRetryDelay;
  static Future<void>? _failedRequestReplay;
  static Future<void>? _logFlush;
  static Future<void>? _quotaLossReport;
  static Timer? _logFlushTimer;
  static String? _logBatchUrl;
  static String? _ingestionDiagnosticsUrl;
  static int _logBatchSize = 25;
  static int _maxQueuedLogs = 1000;
  static Duration _logFlushInterval = const Duration(seconds: 5);
  static int _logFlushFailureCount = 0;
  static bool _logSchedulingEnabled = false;
  static bool _isIsolatingRejectedBatch = false;
  static InstallationAuthManager? _authManager;
  static Future<LogDeliveryState> Function()? _beforeLogFlush;
  static void Function()? _onLogDeviceMissing;
  static void Function(LogDeliveryStatus status)? _onLogDeliveryStatus;
  static void Function(String message)? _apiLog;
  static LogDeliveryState _currentDeliveryState = LogDeliveryState.ready;
  static DateTime? _currentNextRetryAt;
  static const int _maxBackoffSeconds = 60; // Max exponential backoff
  static const int _maxSupportedLogBatchSize = 50;
  static const Duration _requestTimeout = Duration(seconds: 15);
  static const String _nextLogDeliveryAtKey = 'next_log_delivery_at';
  static const String _deliveryPauseReasonKey = 'delivery_pause_reason';
  static const String _dailyLimitPauseReason = 'daily_limit_reached';
  static const String _rateLimitPauseReason = 'rate_limited';
  static const String _quotaPauseIdKey = 'quota_pause_id';
  static const String _quotaUsageDateKey = 'quota_usage_date';
  static const String _quotaLossSummariesKey = 'quota_loss_summaries';
  static const String _deadLetterSummariesKey = 'dead_letter_summaries';

  static Future<Map<String, String>> getHeaders() async {
    final authManager = _authManager;
    if (authManager == null) {
      throw StateError('HttpUtil has not been initialized.');
    }
    return authManager.headers();
  }

  static Future<void> ensureAuthenticated() async {
    final authManager = _authManager;
    if (authManager == null) {
      throw StateError('HttpUtil has not been initialized.');
    }
    await authManager.ensureAuthenticated();
  }

  static void reportDeliveryState(LogDeliveryState state) {
    _emitDeliveryStatus(state);
  }

  /// Initialize Hive
  static Future<void> init({
    required InstallationAuthManager authManager,
    int logBatchSize = 25,
    Duration logFlushInterval = const Duration(seconds: 5),
    int maxQueuedLogs = 1000,
    String? logBatchUrl,
    required String ingestionDiagnosticsUrl,
    String? storagePath,
    Future<LogDeliveryState> Function()? beforeLogFlush,
    void Function()? onLogDeviceMissing,
    void Function(LogDeliveryStatus status)? onLogDeliveryStatus,
    void Function(String message)? apiLog,
  }) async {
    if (logBatchSize <= 0) {
      throw ArgumentError.value(
        logBatchSize,
        'logBatchSize',
        'must be positive',
      );
    }
    if (logBatchSize > _maxSupportedLogBatchSize) {
      throw ArgumentError.value(
        logBatchSize,
        'logBatchSize',
        'must not exceed $_maxSupportedLogBatchSize',
      );
    }
    if (logFlushInterval <= Duration.zero) {
      throw ArgumentError.value(
        logFlushInterval,
        'logFlushInterval',
        'must be positive',
      );
    }
    if (maxQueuedLogs < logBatchSize) {
      throw ArgumentError.value(
        maxQueuedLogs,
        'maxQueuedLogs',
        'must be at least logBatchSize',
      );
    }

    if (_authManager != null) {
      throw StateError('Close the current delivery scope before initializing.');
    }

    _authManager = authManager;
    _beforeLogFlush = beforeLogFlush;
    _onLogDeviceMissing = onLogDeviceMissing;
    _onLogDeliveryStatus = onLogDeliveryStatus;
    _apiLog = apiLog;
    _logBatchSize = logBatchSize;
    _logFlushInterval = logFlushInterval;
    _maxQueuedLogs = maxQueuedLogs;
    _logBatchUrl = logBatchUrl;
    _ingestionDiagnosticsUrl = ingestionDiagnosticsUrl;
    _logSchedulingEnabled = true;
    _isIsolatingRejectedBatch = false;

    _stopRetryDelay = Completer<void>();
    _logFlushFailureCount = 0;

    try {
      await _initializeHive(authManager.deliveryScope, storagePath);
    } catch (_) {
      pauseScheduling();
      _authManager = null;
      await _closeStorage();
      rethrow;
    }
  }

  static Future<void> _initializeHive(String scope, String? storagePath) async {
    if (storagePath != null || kIsWeb) {
      // Hive uses IndexedDB on the web when no filesystem path is supplied.
      Hive.init(storagePath);
    } else {
      final dir = await getApplicationDocumentsDirectory();
      Hive.init(dir.path);
    }
    if (!Hive.isAdapterRegistered(0)) {
      Hive.registerAdapter(FailedRequestAdapter());
    }
    // Legacy boxes were shared between keys and cannot prove ownership.
    _box = await Hive.openBox<FailedRequest>('failed_requests_$scope');
    _pendingLogsBox = await Hive.openBox<dynamic>('pending_logs_$scope');
    _logDeliveryStateBox = await Hive.openBox<dynamic>(
      'log_delivery_state_$scope',
    );
    await _emitPersistedDeliveryState();
    _scheduleLogFlush();
  }

  static Future<void> _emitPersistedDeliveryState() async {
    final pause = await _deliveryPause();
    if (pause == null) {
      _emitDeliveryStatus(LogDeliveryState.ready);
      return;
    }
    _emitDeliveryStatus(
      pause.reason == _dailyLimitPauseReason
          ? LogDeliveryState.dailyLimitReached
          : LogDeliveryState.rateLimited,
      nextRetryAt: pause.retryAt,
    );
  }

  static Future<T> _trackOperation<T>(Future<T> Function() operation) {
    final result = operation();
    final settled = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    _pendingOperations.add(settled);
    unawaited(settled.then((_) => _pendingOperations.remove(settled)));
    return result;
  }

  /// Persist a log and schedule it for batched delivery.
  static Future<void> enqueueLog({
    required String url,
    required Map<String, dynamic> body,
  }) => _trackOperation(() async {
    final box = _pendingLogsBox;
    if (box == null || !box.isOpen) return;

    _logBatchUrl = url;
    while (box.length >= _maxQueuedLogs && box.isNotEmpty) {
      await box.delete(box.keys.first);
      await _recordQuotaEviction();
    }
    await box.add(Map<String, dynamic>.from(body));
    _emitDeliveryStatus(
      _currentDeliveryState,
      nextRetryAt: _currentNextRetryAt,
    );

    if (box.length >= _logBatchSize) {
      unawaited(flushLogs());
    } else {
      _scheduleLogFlush();
    }
  });

  static void _scheduleLogFlush([Duration? delay]) {
    final box = _pendingLogsBox;
    if (!_logSchedulingEnabled ||
        box == null ||
        !box.isOpen ||
        box.isEmpty ||
        _logFlushTimer != null) {
      return;
    }

    _logFlushTimer = Timer(delay ?? _logFlushInterval, () {
      _logFlushTimer = null;
      unawaited(flushLogs());
    });
  }

  /// Immediately send all queued logs, one batch at a time.
  static Future<void> flushLogs() {
    if (!_logSchedulingEnabled) return Future.value();
    final inProgress = _logFlush;
    if (inProgress != null) return inProgress;

    final flush = _flushLogs();
    _logFlush = flush;
    return flush.whenComplete(() {
      _logFlush = null;
    });
  }

  static Future<void> _flushLogs({bool finalFlush = false}) async {
    _logFlushTimer?.cancel();
    _logFlushTimer = null;

    final box = _pendingLogsBox;
    final url = _logBatchUrl;
    if (box == null || !box.isOpen || box.isEmpty || url == null) return;

    final pause = await _deliveryPause();
    if (pause != null) {
      _emitDeliveryStatus(
        pause.reason == _dailyLimitPauseReason
            ? LogDeliveryState.dailyLimitReached
            : LogDeliveryState.rateLimited,
        nextRetryAt: pause.retryAt,
      );
      _scheduleLogFlush(pause.remaining);
      return;
    }

    final beforeFlush = _beforeLogFlush;
    if (beforeFlush != null) {
      try {
        final readiness = await beforeFlush();
        if (readiness != LogDeliveryState.ready) {
          _emitDeliveryStatus(readiness);
          _scheduleLogRetry();
          return;
        }
      } catch (_) {
        _emitDeliveryStatus(LogDeliveryState.offline);
        _scheduleLogRetry();
        return;
      }
    }

    _emitDeliveryStatus(LogDeliveryState.delivering);

    while (box.isNotEmpty && (_logSchedulingEnabled || finalFlush)) {
      final batchSize = _isIsolatingRejectedBatch ? 1 : _logBatchSize;
      final candidateKeys = box.keys.take(batchSize).toList(growable: false);
      final keys = <dynamic>[];
      final invalidKeys = <dynamic>[];
      final logs = <Map<String, dynamic>>[];
      for (final key in candidateKeys) {
        final value = box.get(key);
        if (value is Map) {
          keys.add(key);
          logs.add(Map<String, dynamic>.from(value));
        } else {
          invalidKeys.add(key);
        }
      }
      if (invalidKeys.isNotEmpty) await box.deleteAll(invalidKeys);

      if (logs.isEmpty) {
        continue;
      }

      try {
        final response = await _sendRequest(
          method: 'POST',
          url: url,
          body: {'logs': logs},
        );
        if (response.statusCode == 404) {
          _onLogDeviceMissing?.call();
        }
        final deliveryResponse = LogDeliveryResponse.classify(
          response,
          now: DateTime.now().toUtc(),
        );
        if (deliveryResponse.kind == LogDeliveryResponseKind.dailyLimit ||
            deliveryResponse.kind == LogDeliveryResponseKind.rateLimited) {
          final retryAt = deliveryResponse.retryAt;
          if (retryAt == null) {
            _scheduleLogRetry();
            return;
          }
          await _pauseLogDelivery(
            retryAt: retryAt,
            reason: deliveryResponse.kind == LogDeliveryResponseKind.dailyLimit
                ? _dailyLimitPauseReason
                : _rateLimitPauseReason,
            usageDate: deliveryResponse.usageDate,
          );
          _emitDeliveryStatus(
            deliveryResponse.kind == LogDeliveryResponseKind.dailyLimit
                ? LogDeliveryState.dailyLimitReached
                : LogDeliveryState.rateLimited,
            nextRetryAt: retryAt,
          );
          _logFlushFailureCount = 0;
          _scheduleLogFlush(retryAt.difference(DateTime.now().toUtc()));
          return;
        }
        if (deliveryResponse.kind ==
            LogDeliveryResponseKind.permanentlyRejected) {
          if (logs.length > 1) {
            _isIsolatingRejectedBatch = true;
            continue;
          }
          await _recordDeadLetter(
            log: logs.single,
            reason: response.statusCode == 413
                ? 'payload_too_large'
                : 'validation_rejected',
          );
          await box.deleteAll(keys);
          _emitDeliveryStatus(LogDeliveryState.invalidEvent);
          _isIsolatingRejectedBatch = false;
          _logFlushFailureCount = 0;
          continue;
        }
        if (deliveryResponse.kind ==
            LogDeliveryResponseKind.authenticationRequired) {
          _emitDeliveryStatus(LogDeliveryState.authenticationRequired);
          _scheduleLogRetry();
          return;
        }
        if (deliveryResponse.kind != LogDeliveryResponseKind.success) {
          _emitDeliveryStatus(LogDeliveryState.offline);
          _scheduleLogRetry();
          return;
        }
      } catch (_) {
        _emitDeliveryStatus(LogDeliveryState.offline);
        _scheduleLogRetry();
        return;
      }

      _logFlushFailureCount = 0;
      await box.deleteAll(keys);
      _emitDeliveryStatus(LogDeliveryState.delivering);
    }
    _isIsolatingRejectedBatch = false;
    _emitDeliveryStatus(LogDeliveryState.ready);
  }

  static Future<void> _recordDeadLetter({
    required Map<String, dynamic> log,
    required String reason,
  }) async {
    final state = _logDeliveryStateBox;
    if (state == null || !state.isOpen) return;
    final summaries = DeadLetterSummary.record(
      storedSummaries: state.get(_deadLetterSummariesKey),
      log: log,
      reason: reason,
      rejectedAt: DateTime.now().toUtc(),
    );
    await state.put(_deadLetterSummariesKey, summaries);
  }

  static Future<({Duration remaining, String? reason, DateTime retryAt})?>
  _deliveryPause() async {
    final state = _logDeliveryStateBox;
    if (state == null || !state.isOpen) return null;

    final stored = state.get(_nextLogDeliveryAtKey);
    final retryAt = stored is String
        ? DateTime.tryParse(stored)?.toUtc()
        : null;
    final now = DateTime.now().toUtc();
    if (retryAt != null && retryAt.isAfter(now)) {
      final reason = state.get(_deliveryPauseReasonKey);
      return (
        remaining: retryAt.difference(now),
        reason: reason is String ? reason : null,
        retryAt: retryAt,
      );
    }

    if (stored != null || state.containsKey(_deliveryPauseReasonKey)) {
      await state.deleteAll([_nextLogDeliveryAtKey, _deliveryPauseReasonKey]);
    }
    return null;
  }

  static void _emitDeliveryStatus(
    LogDeliveryState deliveryState, {
    DateTime? nextRetryAt,
  }) {
    _currentDeliveryState = deliveryState;
    _currentNextRetryAt = nextRetryAt?.toUtc();
    try {
      _onLogDeliveryStatus?.call(
        LogDeliveryStatus(
          state: deliveryState,
          queuedLogs: _pendingLogsBox?.length ?? 0,
          nextRetryAt: _currentNextRetryAt,
        ),
      );
    } catch (_) {
      // Host diagnostics must never affect request delivery.
    }
  }

  static Future<void> _pauseLogDelivery({
    required DateTime retryAt,
    required String reason,
    String? usageDate,
  }) async {
    final state = _logDeliveryStateBox;
    if (state == null || !state.isOpen) return;
    await state.putAll({
      _nextLogDeliveryAtKey: retryAt.toUtc().toIso8601String(),
      _deliveryPauseReasonKey: reason,
    });
    if (reason == _dailyLimitPauseReason && usageDate == null) {
      await state.deleteAll([_quotaPauseIdKey, _quotaUsageDateKey]);
    } else if (reason == _dailyLimitPauseReason) {
      final existingUsageDate = state.get(_quotaUsageDateKey);
      final existingPauseId = state.get(_quotaPauseIdKey);
      if (existingUsageDate != usageDate || existingPauseId is! String) {
        await state.putAll({
          _quotaPauseIdKey: UUIDGenerator.instance.generate(),
          _quotaUsageDateKey: usageDate,
        });
      }
    }
  }

  static Future<void> _recordQuotaEviction() async {
    final state = _logDeliveryStateBox;
    if (state == null ||
        !state.isOpen ||
        state.get(_deliveryPauseReasonKey) != _dailyLimitPauseReason) {
      return;
    }

    final pauseId = state.get(_quotaPauseIdKey);
    final usageDate = state.get(_quotaUsageDateKey);
    if (pauseId is! String || usageDate is! String) return;

    final summaries = QuotaLossSummary.recordEviction(
      storedSummaries: state.get(_quotaLossSummariesKey),
      pauseId: pauseId,
      usageDate: usageDate,
      occurredAt: DateTime.now().toUtc(),
    );
    await state.put(_quotaLossSummariesKey, summaries);
  }

  static Future<void> reportQuotaLosses() {
    final inProgress = _quotaLossReport;
    if (inProgress != null) return inProgress;

    final report = _reportQuotaLosses();
    _quotaLossReport = report;
    return report.whenComplete(() => _quotaLossReport = null);
  }

  static Future<void> _reportQuotaLosses() async {
    final state = _logDeliveryStateBox;
    final url = _ingestionDiagnosticsUrl;
    if (state == null ||
        !state.isOpen ||
        url == null ||
        !(_authManager?.usesInstallationToken ?? false)) {
      return;
    }

    final pending = QuotaLossSummary.pendingSummaries(
      state.get(_quotaLossSummariesKey),
    );
    for (final summary in pending) {
      late final http.Response response;
      try {
        response = await _sendRequest(method: 'POST', url: url, body: summary);
      } catch (_) {
        return;
      }
      if (response.statusCode < 200 || response.statusCode >= 300) return;

      Map<String, dynamic> acknowledgement;
      try {
        final decoded = jsonDecode(response.body);
        if (decoded is! Map) return;
        acknowledgement = Map<String, dynamic>.from(decoded);
      } catch (_) {
        return;
      }
      final pauseId = acknowledgement['pause_id'];
      final droppedLogs = acknowledgement['dropped_logs'];
      if (acknowledgement['acknowledged'] != true ||
          pauseId != summary['pause_id'] ||
          droppedLogs is! int) {
        return;
      }

      final remaining = QuotaLossSummary.acknowledge(
        storedSummaries: state.get(_quotaLossSummariesKey),
        pauseId: pauseId as String,
        droppedLogs: droppedLogs,
      );
      if (remaining.isEmpty) {
        await state.delete(_quotaLossSummariesKey);
      } else {
        await state.put(_quotaLossSummariesKey, remaining);
      }
    }
  }

  static void _scheduleLogRetry() {
    _logFlushFailureCount += 1;
    final exponent = min(_logFlushFailureCount - 1, 6);
    final seconds = min(
      _logFlushInterval.inSeconds * pow(2, exponent).toInt(),
      _maxBackoffSeconds,
    );
    _scheduleLogFlush(Duration(seconds: max(1, seconds)));
  }

  static void pauseScheduling() {
    _logSchedulingEnabled = false;
    _logFlushTimer?.cancel();
    _logFlushTimer = null;
    final stopRetryDelay = _stopRetryDelay;
    if (stopRetryDelay != null && !stopRetryDelay.isCompleted) {
      stopRetryDelay.complete();
    }
  }

  static Future<void> dispose({bool flush = true}) async {
    pauseScheduling();
    try {
      await Future.wait([
        if (_logFlush case final flush?) flush,
        if (_quotaLossReport case final report?) report,
        if (_failedRequestReplay case final replay?) replay,
        ..._pendingOperations,
      ]);
      if (flush) await _flushLogs(finalFlush: true);
    } finally {
      _authManager?.dispose();
      _authManager = null;
      await _closeStorage();
    }
  }

  static Future<void> _closeStorage() async {
    final failedRequests = _box;
    final pendingLogs = _pendingLogsBox;
    final deliveryState = _logDeliveryStateBox;
    _box = null;
    _pendingLogsBox = null;
    _logDeliveryStateBox = null;
    await Future.wait([
      if (failedRequests != null) failedRequests.close(),
      if (pendingLogs != null) pendingLogs.close(),
      if (deliveryState != null) deliveryState.close(),
    ]);
  }

  static Future<http.Response> _sendRequest({
    required String method,
    required String url,
    Map<String, dynamic>? body,
  }) async {
    final authManager = _authManager;
    if (authManager == null) {
      throw StateError('HttpUtil has not been initialized.');
    }

    for (var attempt = 0; attempt < 2; attempt++) {
      final headers = await authManager.headers();
      final uri = Uri.parse(url);
      final encodedBody = body == null ? null : jsonEncode(body);
      _emitApiLog(
        formatApiRequest(
          method: method,
          url: url,
          headers: headers,
          payload: body,
        ),
      );
      late final http.Response response;
      try {
        response = switch (method) {
          'GET' =>
            await http.get(uri, headers: headers).timeout(_requestTimeout),
          'PUT' =>
            await http
                .put(uri, headers: headers, body: encodedBody)
                .timeout(_requestTimeout),
          _ =>
            await http
                .post(uri, headers: headers, body: encodedBody)
                .timeout(_requestTimeout),
        };
        _emitApiLog(
          formatApiResponse(
            method: method,
            url: url,
            statusCode: response.statusCode,
            body: response.body,
          ),
        );
      } catch (error) {
        _emitApiLog('[API] $method $url -> failed: $error');
        rethrow;
      }
      if (response.statusCode != 401 ||
          !authManager.usesInstallationToken ||
          attempt > 0) {
        return response;
      }
      await authManager.recoverFromUnauthorized();
    }
    throw StateError('Authentication retry did not produce a response.');
  }

  /// Send GET request
  ///
  static Future<http.Response?> get({required String url}) =>
      _trackOperation(() async {
        try {
          final response = await _sendRequest(method: 'GET', url: url);

          // 200–299: success, 400–499: client error (do not save)
          if (response.statusCode >= 200 && response.statusCode < 300) {
            return response;
          }

          return null;
        } catch (e) {
          return null;
        }
      });

  /// Send POST request
  static Future<http.Response?> post({
    required String url,
    required Map<String, dynamic> body,
    bool queueOnFailure = true,
  }) => _trackOperation(
    () => _writeRequest('POST', url, body, queueOnFailure: queueOnFailure),
  );

  /// Send PUT request
  static Future<http.Response?> put({
    required String url,
    required Map<String, dynamic> body,
  }) => _trackOperation(() => _writeRequest('PUT', url, body));

  static Future<http.Response?> _writeRequest(
    String method,
    String url,
    Map<String, dynamic> body, {
    bool queueOnFailure = true,
  }) async {
    try {
      final response = await _sendRequest(method: method, url: url, body: body);
      final status = response.statusCode;
      if ((status >= 200 && status < 300) || (status >= 400 && status < 500)) {
        return response;
      }
    } catch (_) {
      // Retry transport errors and other transient failures through the queue.
    }
    if (queueOnFailure) await _saveFailedRequest(url, body, method: method);
    return null;
  }

  /// Save failed request to Hive
  static Future<void> _saveFailedRequest(
    String url,
    Map<String, dynamic> body, {
    required String method,
  }) async {
    final box = _box;
    if (box == null || !box.isOpen) return;

    final request = FailedRequest(
      url: url,
      headers: const {},
      body: body,
      retryCount: 0,
      method: method,
    );
    await box.add(request);
  }

  /// Persist a review event before attempting delivery via the scoped outbox.
  static Future<void> queueReviewEvent({
    required String url,
    required Map<String, dynamic> body,
  }) => _trackOperation(() async {
    if (!_logSchedulingEnabled ||
        !(_authManager?.usesInstallationToken ?? false)) {
      return;
    }
    await _saveFailedRequest(url, body, method: 'POST');
    unawaited(_replayAfterCurrent(_box, _failedRequestReplay));
  });

  static Future<void> _replayAfterCurrent(
    Box<FailedRequest>? box,
    Future<void>? replay,
  ) async {
    try {
      // An in-flight replay may have taken its snapshot before this event.
      if (replay != null) await replay;
      if (identical(box, _box)) await retryFailedRequests();
    } catch (_) {
      // The stored event remains available for the next replay.
    }
  }

  /// Retry all failed requests with exponential backoff
  static Future<void> retryFailedRequests() {
    final box = _box;
    if (!_logSchedulingEnabled || box == null || !box.isOpen) {
      return Future.value();
    }
    return _failedRequestReplay ??= _replayFailedRequests(box).whenComplete(() {
      _failedRequestReplay = null;
    });
  }

  static Future<void> _replayFailedRequests(Box<FailedRequest> box) async {
    for (final key in box.keys.toList()) {
      if (!_logSchedulingEnabled) break;
      final request = box.get(key);
      if (request == null) continue;

      try {
        final response = await _sendRequest(
          method: request.method,
          url: request.url,
          body: request.body,
        );

        if (response.statusCode >= 200 && response.statusCode < 300) {
          await request.delete(); // Remove if successful
        } else {
          request.retryCount += 1;
          await request.save();
        }
      } catch (e) {
        request.retryCount += 1;
        await request.save();
      } finally {
        final delaySeconds = min(
          pow(2, request.retryCount).toInt(),
          _maxBackoffSeconds,
        );
        if (request.retryCount > 0 && _logSchedulingEnabled) {
          final delay = Completer<void>();
          final timer = Timer(Duration(seconds: delaySeconds), delay.complete);
          try {
            await Future.any([delay.future, _stopRetryDelay!.future]);
          } finally {
            timer.cancel();
          }
        }
      }
    }
  }

  static void _emitApiLog(String message) {
    try {
      _apiLog?.call(message);
    } catch (_) {
      // Diagnostics must never affect request delivery.
    }
  }
}
