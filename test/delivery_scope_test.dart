import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:simple_app_logger/service/http_util.dart';
import 'package:simple_app_logger/service/installation_auth.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:simple_app_logger/simple_app_logger.dart';
import 'package:simple_app_logger/util/prefs.dart';

import 'installation_auth_test.dart' show MemoryTokenStore, tokenResponse;

const _base = 'https://example.test';
const _batchUrl = '$_base/api/logs/batch';
const _writeUrl = '$_base/api/devices/update';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('sends SDK actions using the existing ingestion field', () async {
    final storage = await Directory.systemTemp.createTemp('logger-actions-');
    addTearDown(() async {
      SimpleAppLogger.isInit = false;
      await HttpUtil.dispose(flush: false);
      await Hive.close();
      await storage.delete(recursive: true);
    });
    SharedPreferences.setMockInitialValues({
      'simple_logger_instanceId': 'demo',
    });
    await PrefsUtil.init();

    final actions = <String>[];
    await http.runWithClient(
      () async {
        await HttpUtil.init(
          authManager: InstallationAuthManager(
            apiKey: 'project-key',
            baseUrl: _base,
            installationId: 'demo',
            platform: 'android',
            appVersion: '1.0.0',
            useInstallationAuth: false,
          ),
          ingestionDiagnosticsUrl:
              '$_base/api/installations/ingestion-diagnostics',
          logBatchUrl: _batchUrl,
          storagePath: storage.path,
        );
        SimpleAppLogger.isInit = true;
        await SimpleAppLogger.info('Checkout started', action: 'checkout');
        await SimpleAppLogger.warning('Slow response', action: 'checkout_slow');
        await SimpleAppLogger.error('Payment failed', action: 'payment');
        await SimpleAppLogger.recordUnhandledError(
          StateError('Test error'),
          StackTrace.empty,
          action: 'uncaught_crash',
        );
        await SimpleAppLogger.recordUnhandledError(
          StateError('Zone error'),
          StackTrace.empty,
        );
        await SimpleAppLogger.info('No action attached');
        await HttpUtil.flushLogs();
      },
      () => MockClient((request) async {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        actions.addAll(
          (body['logs'] as List).map((event) => event['tag'] as String),
        );
        return http.Response('{}', 201);
      }),
    );

    expect(actions, [
      'checkout',
      'checkout_slow',
      'payment',
      'uncaught_crash',
      'zone_crash',
      '',
    ]);
  });

  test('replays a persisted review event with its original payload', () async {
    final storage = await Directory.systemTemp.createTemp(
      'logger-review-event-',
    );
    addTearDown(() async {
      await HttpUtil.dispose(flush: false);
      await Hive.close();
      await storage.delete(recursive: true);
    });
    final tokens = MemoryTokenStore();
    Future<void> open() => HttpUtil.init(
      authManager: InstallationAuthManager(
        apiKey: 'project-key',
        baseUrl: _base,
        installationId: 'test-installation',
        platform: 'ios',
        appVersion: '1.0.0',
        useInstallationAuth: true,
        tokenStore: tokens,
        client: MockClient((_) async => tokenResponse('installation-token')),
      ),
      ingestionDiagnosticsUrl: '$_base/api/installations/ingestion-diagnostics',
      storagePath: storage.path,
    );

    const eventUrl =
        '$_base/api/instances/review-requests/5107beed-3163-40cc-8324-35656949f77c/events';
    const event = {
      'event_id': '4408ee00-8a6f-4d52-9c60-61740d5abfbe',
      'event_type': 'rate_app_tapped',
      'occurred_at': '2026-11-30T20:20:00Z',
    };
    final firstAttempt = Completer<void>();
    final delivered = <Object?>[];
    var online = false;
    await http.runWithClient(
      () async {
        await open();
        await HttpUtil.queueReviewEvent(url: eventUrl, body: event);
        await firstAttempt.future;
        await HttpUtil.dispose(flush: false);

        online = true;
        await open();
        await HttpUtil.retryFailedRequests();
        await HttpUtil.retryFailedRequests();
        expect(delivered, [event]);
      },
      () => MockClient((request) async {
        expect(request.url.toString(), eventUrl);
        expect(
          request.headers['authorization'],
          'Installation installation-token',
        );
        if (!online) {
          firstAttempt.complete();
          return http.Response('{}', 429);
        }
        delivered.add(jsonDecode(request.body));
        return http.Response('{"status":"already_recorded"}', 200);
      }),
    );
  });

  test(
    'keeps pending logs and failed requests in their original scope',
    () async {
      final storage = await Directory.systemTemp.createTemp('logger-scope-');
      addTearDown(() async {
        await HttpUtil.dispose(flush: false);
        await Hive.close();
        await storage.delete(recursive: true);
      });

      Hive.init(storage.path);
      final legacy = await Hive.openBox<dynamic>('pending_logs');
      await legacy.add({'id': 'legacy-unknown-project'});
      await legacy.close();

      final deliveries = <(String?, String)>[];
      final inFlight = Completer<http.Response>();
      var firstWrite = true;
      final backend = MockClient((request) async {
        if (request.url.toString() == _writeUrl && firstWrite) {
          firstWrite = false;
          return inFlight.future;
        }
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        final id = request.url.toString() == _batchUrl
            ? (body['logs'] as List).single['id'] as String
            : body['id'] as String;
        deliveries.add((request.headers['authorization'], id));
        return http.Response('{}', 201);
      });

      Future<void> open(String key) async {
        await HttpUtil.init(
          authManager: InstallationAuthManager(
            apiKey: key,
            baseUrl: _base,
            installationId: 'test-installation',
            platform: 'android',
            appVersion: '1.0.0',
            useInstallationAuth: false,
          ),
          ingestionDiagnosticsUrl:
              '$_base/api/installations/ingestion-diagnostics',
          logBatchUrl: _batchUrl,
          storagePath: storage.path,
        );
      }

      await http.runWithClient(() async {
        await open('project-a');
        await HttpUtil.enqueueLog(url: _batchUrl, body: {'id': 'a-log'});
        final write = HttpUtil.put(url: _writeUrl, body: {'id': 'a-write'});
        final closing = HttpUtil.dispose(flush: false);
        inFlight.complete(http.Response('{}', 503));
        await write;
        await closing;

        await open('project-b');
        await HttpUtil.enqueueLog(url: _batchUrl, body: {'id': 'b-log'});
        await HttpUtil.retryFailedRequests();
        await HttpUtil.flushLogs();
        expect(deliveries, [('ApiKey project-b', 'b-log')]);
        await HttpUtil.dispose(flush: false);

        await open('project-a');
        await HttpUtil.retryFailedRequests();
        await HttpUtil.flushLogs();
        expect(deliveries, [
          ('ApiKey project-b', 'b-log'),
          ('ApiKey project-a', 'a-write'),
          ('ApiKey project-a', 'a-log'),
        ]);
      }, () => backend);

      final stillQuarantined = await Hive.openBox<dynamic>('pending_logs');
      expect(stillQuarantined.values.single, {'id': 'legacy-unknown-project'});
      await stillQuarantined.close();
    },
  );
}
