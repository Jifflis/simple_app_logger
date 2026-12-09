import 'dart:async';
import 'dart:convert';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:simple_app_logger/service/installation_auth.dart';
import 'package:simple_app_logger/service/http_util.dart';
import 'package:simple_app_logger/service/log_delivery_status.dart';
import 'package:simple_app_logger/service/review_prompt.dart';
import 'package:simple_app_logger/util/date_util.dart';
import 'package:simple_app_logger/util/device_info.dart';
import 'package:simple_app_logger/util/package_version.dart';
import 'package:simple_app_logger/util/prefs.dart';
import 'package:simple_app_logger/util/uuid_util.dart';

export 'package:simple_app_logger/service/log_delivery_status.dart';

class SimpleAppLogger {
  SimpleAppLogger._();

  static const String _apiBaseUrl = 'https://api.app-logger.com';

  static late String apiKey;

  static bool isInit = false;
  static StreamSubscription<List<ConnectivityResult>>?
  _connectivitySubscription;
  static Future<void>? _recovery;
  static Future<void> _lifecycle = Future.value();
  static bool _isClosing = false;
  static bool _deviceInitialized = false;
  static String _appVersion = '';
  static ReviewPrompt? _reviewPrompt;
  static FlutterExceptionHandler? _previousFlutterErrorHandler;
  static bool Function(Object error, StackTrace stack)?
  _previousPlatformErrorHandler;
  static bool _capturesUnhandledErrors = false;
  static final StreamController<LogDeliveryStatus> _deliveryStatusController =
      StreamController<LogDeliveryStatus>.broadcast(sync: true);
  static LogDeliveryStatus _deliveryStatus = const LogDeliveryStatus(
    state: LogDeliveryState.ready,
    queuedLogs: 0,
  );

  /// The latest privacy-safe log delivery state.
  static LogDeliveryStatus get deliveryStatus => _deliveryStatus;

  /// Broadcasts delivery-state changes without exposing queued log contents.
  static Stream<LogDeliveryStatus> get deliveryStates =>
      _deliveryStatusController.stream;

  static String _endpoint(String path) {
    final normalizedPath = path.startsWith('/') ? path : '/$path';
    return '$_apiBaseUrl$normalizedPath';
  }

  static String _getPlatform() {
    if (kIsWeb) return 'Web';

    return switch (defaultTargetPlatform) {
      TargetPlatform.android => 'Android',
      TargetPlatform.iOS => 'iOS',
      TargetPlatform.macOS => 'macOS',
      TargetPlatform.windows => 'Windows',
      TargetPlatform.linux => 'Linux',
      TargetPlatform.fuchsia => 'Fuchsia',
    };
  }

  static Future<void> init({
    required String key,
    int batchSize = 25,
    Duration flushInterval = const Duration(seconds: 5),
    int maxQueuedLogs = 1000,
    String? appVersion,
    bool useInstallationAuth = true,
    bool captureUnhandledError = false,
    void Function(String message)? apiLog,
  }) => _serializeLifecycle(() async {
    if (isInit) await _shutdown(flush: false);
    await PrefsUtil.init();
    apiKey = key;

    final resolvedAppVersion =
        appVersion ?? formatPackageVersion(await PackageInfo.fromPlatform());
    _appVersion = resolvedAppVersion;
    final platform = _getPlatform().toLowerCase();
    final supportsInstallationAuth =
        useInstallationAuth &&
        !kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.android ||
            defaultTargetPlatform == TargetPlatform.iOS ||
            defaultTargetPlatform == TargetPlatform.macOS ||
            defaultTargetPlatform == TargetPlatform.windows);
    final authManager = InstallationAuthManager(
      apiKey: apiKey,
      baseUrl: _apiBaseUrl,
      installationId: getInstanceId(),
      platform: platform,
      appVersion: resolvedAppVersion,
      useInstallationAuth: supportsInstallationAuth,
      apiLog: apiLog,
    );
    await authManager.initialize();

    try {
      await HttpUtil.init(
        authManager: authManager,
        logBatchSize: batchSize,
        logFlushInterval: flushInterval,
        maxQueuedLogs: maxQueuedLogs,
        logBatchUrl: _endpoint('/api/logs/batch'),
        ingestionDiagnosticsUrl: _endpoint(
          '/api/installations/ingestion-diagnostics',
        ),
        beforeLogFlush: _deliveryReadiness,
        onLogDeviceMissing: () => _deviceInitialized = false,
        onLogDeliveryStatus: _updateDeliveryStatus,
        apiLog: apiLog,
      );
    } catch (_) {
      authManager.dispose();
      rethrow;
    }
    if (supportsInstallationAuth && ReviewPrompt.supportsPlatform(platform)) {
      late final ReviewPrompt prompt;
      prompt = ReviewPrompt(
        platform: platform,
        storageKey: 'simple_logger_pending_review_${authManager.deliveryScope}',
        isActive: () => identical(_reviewPrompt, prompt) && !_isClosing,
        logRateTap: () => info('Tapped Rate app', action: 'tap_rate_app'),
        logDeferred: () =>
            info('Tapped Remind me later', action: 'defer_app_review'),
        claim: () async {
          final response = await HttpUtil.post(
            url: _endpoint('/api/instances/review-requests/claim'),
            body: {'instance_id': authManager.installationId},
            queueOnFailure: false,
          );
          if (response?.statusCode != 200) return null;
          return ReviewClaim.fromResponse(jsonDecode(response!.body));
        },
        recordEvent: (requestId, event) => HttpUtil.queueReviewEvent(
          url: _endpoint('/api/instances/review-requests/$requestId/events'),
          body: event,
        ),
      );
      _reviewPrompt = prompt;
    }
    isInit = true;
    _deviceInitialized = false;
    _configureUnhandledErrorCapture(captureUnhandledError);

    await _connectivitySubscription?.cancel();
    _connectivitySubscription = Connectivity().onConnectivityChanged.listen((
      List<ConnectivityResult> results,
    ) {
      if (results.any((result) => result != ConnectivityResult.none)) {
        unawaited(_recoverAndFlush());
      }
    });
    unawaited(_recoverAndFlush());
  });

  static String getInstanceId() {
    String instanceId =
        PrefsUtil.prefs.getString('simple_logger_instanceId') ??
        UUIDGenerator.instance.generate();

    PrefsUtil.prefs.setString('simple_logger_instanceId', instanceId);

    return instanceId;
  }

  static Future<LogDeliveryState> _deliveryReadiness() async {
    if (!isInit) return LogDeliveryState.authenticationRequired;
    try {
      await HttpUtil.ensureAuthenticated();
      if (_deviceInitialized) return LogDeliveryState.ready;

      final deviceId = await DeviceHelper.getDeviceId();
      final deviceIdKind = deviceId == null
          ? null
          : DeviceHelper.getDeviceIdKind();
      String instanceId = getInstanceId();

      String deviceName = await DeviceHelper.getDeviceName();
      String deviceModel = await DeviceHelper.getDeviceModel();
      String? deviceVersion = await DeviceHelper.getDeviceVersion();
      String actualDate = DateUtil.getDateNowInUTC();
      String platform = _getPlatform();

      final response = await HttpUtil.post(
        url: _endpoint('/api/devices/init'),
        body: {
          'instance_id': instanceId,
          'actual_log_time': actualDate,
          'name': deviceName,
          'model': deviceModel,
          'platform': platform,
          'device_id': deviceId,
          'device_id_kind': deviceIdKind,
          'app_version': _appVersion,
          'device_version': deviceVersion,
        },
        queueOnFailure: false,
      );
      _deviceInitialized =
          response != null &&
          response.statusCode >= 200 &&
          response.statusCode < 300;
      if (_deviceInitialized) return LogDeliveryState.ready;
      if (response?.statusCode == 401 || response?.statusCode == 403) {
        return LogDeliveryState.authenticationRequired;
      }
      return LogDeliveryState.offline;
    } on InstallationRevokedException {
      return LogDeliveryState.authenticationRequired;
    } catch (_) {
      return LogDeliveryState.offline;
    }
  }

  static Future<bool> _ensureDeliveryReady() async {
    final readiness = await _deliveryReadiness();
    if (readiness != LogDeliveryState.ready) {
      HttpUtil.reportDeliveryState(readiness);
      return false;
    }
    return true;
  }

  static void _updateDeliveryStatus(LogDeliveryStatus status) {
    if (_deliveryStatus == status) return;
    _deliveryStatus = status;
    _deliveryStatusController.add(status);
  }

  static Future<void> _recoverAndFlush() {
    if (_isClosing || !isInit) return Future.value();
    final inProgress = _recovery;
    if (inProgress != null) return inProgress;
    final recovery = _performRecovery();
    _recovery = recovery;
    return recovery.whenComplete(() => _recovery = null);
  }

  static Future<void> _performRecovery() async {
    if (!await _ensureDeliveryReady()) return;
    try {
      await HttpUtil.reportQuotaLosses();
    } catch (_) {
      // Diagnostics reporting must never block ordinary log delivery.
    }
    await HttpUtil.retryFailedRequests();
    await HttpUtil.flushLogs();
  }

  static Future<void> _log(
    String level,
    String message, {
    required String action,
  }) async {
    if (!isInit || _isClosing) return;

    var url = _endpoint('/api/logs/batch');

    var body = {
      'id': UUIDGenerator.instance.generate(),
      'instance_id': getInstanceId(),
      'actual_log_time': DateUtil.getDateNowInUTC(),
      'message': message,
      'level': level,
      // The ingestion API uses 'tag' for the action label.
      'tag': action,
    };

    await HttpUtil.enqueueLog(url: url, body: body);
  }

  static Future<void> updateDevice(Map<String, dynamic> body) async {
    if (!isInit || _isClosing) return;

    await HttpUtil.put(
      url: _endpoint('/api/devices/${getInstanceId()}'),
      body: body,
    );
  }

  static Future<void> setCustomField({
    required String fieldName,
    required String value,
    String type = 'text',
  }) async {
    if (!isInit || _isClosing) return;

    await HttpUtil.post(
      url: _endpoint('/api/custom-field'),
      body: {
        'instance_id': getInstanceId(),
        'name': fieldName,
        'value': value,
        'field_type': type,
      },
    );
  }

  /// Checks for a queued review request when the host screen is ready.
  ///
  /// Call from a mounted, current route under a MaterialApp after the screen
  /// has rendered. The returned future completes after the dialog closes, or
  /// immediately when the request cannot be presented.
  /// A deferred request is stored locally and can be shown on the next launch.
  static Future<void> maybePromptForReview(BuildContext context) =>
      _reviewPrompt?.maybePrompt(context) ?? Future.value();

  static Future<bool> shouldReview() async {
    if (!isInit || _isClosing) return false;

    try {
      var result = await HttpUtil.get(
        url: _endpoint('/api/instances/${getInstanceId()}'),
      );

      if (result == null) {
        return false;
      }

      var body = jsonDecode(result.body);

      return body['message'] == 'Record found';
    } catch (_) {
      return false;
    }
  }

  static Future<void> info(String message, {String action = ''}) =>
      _log('info', message, action: action);

  static Future<void> error(String message, {String action = ''}) =>
      _log('error', message, action: action);

  /// Records an error caught by an application-owned error zone.
  static Future<void> recordUnhandledError(
    Object error,
    StackTrace stack, {
    String action = 'zone_crash',
  }) => _log('error', '$error\n$stack', action: action);

  static Future<void> warning(String message, {String action = ''}) =>
      _log('warning', message, action: action);

  /// Immediately sends any logs waiting in the local batch queue.
  static Future<void> flush() async {
    if (!isInit || _isClosing) return;
    await _recoverAndFlush();
  }

  /// Flushes queued logs and stops the batching timer.
  static Future<void> dispose() =>
      _serializeLifecycle(() => _shutdown(flush: true));

  static Future<void> _serializeLifecycle(Future<void> Function() operation) {
    final result = _lifecycle.then((_) => operation());
    _lifecycle = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return result;
  }

  static Future<void> _shutdown({required bool flush}) async {
    if (!isInit) return;
    _isClosing = true;
    _reviewPrompt = null;
    HttpUtil.pauseScheduling();
    _removeUnhandledErrorCapture();
    try {
      await _connectivitySubscription?.cancel();
      _connectivitySubscription = null;
      await _recovery;
    } finally {
      try {
        await HttpUtil.dispose(flush: flush);
      } finally {
        isInit = false;
        _isClosing = false;
      }
    }
  }

  static void _configureUnhandledErrorCapture(bool enabled) {
    _removeUnhandledErrorCapture();
    if (!enabled) return;

    _capturesUnhandledErrors = true;
    _previousFlutterErrorHandler = FlutterError.onError;
    FlutterError.onError = (details) {
      unawaited(
        recordUnhandledError(
          details.exception,
          details.stack ?? StackTrace.current,
          action: 'unhandled_error',
        ),
      );
      final previousHandler = _previousFlutterErrorHandler;
      if (previousHandler != null) {
        previousHandler(details);
      } else {
        FlutterError.presentError(details);
      }
    };

    final dispatcher = PlatformDispatcher.instance;
    _previousPlatformErrorHandler = dispatcher.onError;
    dispatcher.onError = (error, stack) {
      unawaited(recordUnhandledError(error, stack, action: 'uncaught_crash'));
      return _previousPlatformErrorHandler?.call(error, stack) ?? false;
    };
  }

  static void _removeUnhandledErrorCapture() {
    if (!_capturesUnhandledErrors) return;
    FlutterError.onError = _previousFlutterErrorHandler;
    PlatformDispatcher.instance.onError = _previousPlatformErrorHandler;
    _previousFlutterErrorHandler = null;
    _previousPlatformErrorHandler = null;
    _capturesUnhandledErrors = false;
  }
}
