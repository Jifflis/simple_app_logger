import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:simple_app_logger/service/review_prompt.dart';
import 'package:simple_app_logger/util/prefs.dart';

const _requestId = '5107beed-3163-40cc-8324-35656949f77c';

void main() {
  testWidgets('Remind me later defers locally until the next launch', (
    tester,
  ) async {
    final claim = Completer<ReviewClaim?>();
    const storageKey = 'pending-review-test';
    SharedPreferences.setMockInitialValues({});
    await PrefsUtil.init();
    var checked = 0;
    var loggedTaps = 0;
    var loggedDeferrals = 0;
    final events = <String>[];
    final prompt = ReviewPrompt(
      platform: 'ios',
      storageKey: storageKey,
      logRateTap: () async => loggedTaps++,
      logDeferred: () async => loggedDeferrals++,
      isActive: () => true,
      claim: () {
        checked++;
        return claim.future;
      },
      recordEvent: (_, event) async =>
          events.add(event['event_type'] as String),
    );
    final context = await _screen(tester);
    final first = prompt.maybePrompt(context);
    await prompt.maybePrompt(context);
    claim.complete(
      const ReviewClaim(
        requestId: _requestId,
        platform: 'ios',
        destination: '123456789',
      ),
    );
    await tester.pumpAndSettle();
    expect(checked, 1);
    expect(find.text('Rate this app?'), findsOneWidget);

    await prompt.maybePrompt(context);
    await tester.tap(find.text('Remind me later'));
    await tester.pumpAndSettle();
    await first;
    await prompt.maybePrompt(context);
    expect(find.byType(AlertDialog), findsNothing);
    expect(checked, 1);
    expect(loggedTaps, 0);
    expect(loggedDeferrals, 1);
    expect(events, isEmpty);
    expect(PrefsUtil.prefs.containsKey(storageKey), isTrue);

    final reopened = ReviewPrompt(
      platform: 'ios',
      storageKey: storageKey,
      logRateTap: () async {
        loggedTaps++;
        throw StateError('Log storage unavailable');
      },
      isActive: () => true,
      claim: () async {
        checked++;
        return null;
      },
      recordEvent: (_, event) async =>
          events.add(event['event_type'] as String),
      openStoreListing: ({appStoreId, microsoftStoreId}) async {
        expect(appStoreId, '123456789');
      },
    );
    final shownAgain = reopened.maybePrompt(context);
    await tester.pumpAndSettle();
    expect(find.text('Rate this app?'), findsOneWidget);
    expect(checked, 1);
    await tester.tap(find.text('Rate app'));
    await tester.pumpAndSettle();
    await shownAgain;
    expect(find.byType(AlertDialog), findsNothing);
    expect(PrefsUtil.prefs.containsKey(storageKey), isFalse);
    expect(loggedTaps, 1);
    expect(events, ['rate_app_tapped', 'store_handoff_completed']);
  });

  for (final platform in ['ios', 'android', 'windows']) {
    testWidgets('$platform store handoff can be retried after failure', (
      tester,
    ) async {
      final events = <Map<String, dynamic>>[];
      final destination = switch (platform) {
        'ios' => '123456789',
        'windows' => '9NM1S5XRR77R',
        _ => 'https://play.google.com/store/apps/details?id=com.example.app',
      };
      final storeIds = <(String?, String?)>[];
      final storeUrls = <String>[];
      if (platform == 'windows') {
        const channel = MethodChannel('plugins.flutter.io/url_launcher');
        final messenger = tester.binding.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(channel, (call) async {
          expect(call.method, 'launch');
          storeUrls.add(call.arguments['url'] as String);
          return storeUrls.length > 1;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      }
      expect(ReviewPrompt.supportsPlatform(platform), isTrue);
      final prompt = ReviewPrompt(
        platform: platform,
        isActive: () => true,
        claim: () async => ReviewClaim(
          requestId: _requestId,
          platform: platform,
          destination: destination,
        ),
        recordEvent: (requestId, event) async {
          expect(requestId, _requestId);
          events.add(event);
        },
        openStoreListing: platform == 'windows'
            ? null
            : ({appStoreId, microsoftStoreId}) async {
                storeIds.add((appStoreId, microsoftStoreId));
                if (storeIds.length == 1) throw StateError('Store unavailable');
              },
      );
      final context = await _screen(tester);
      final shown = prompt.maybePrompt(context);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Rate app'));
      await tester.pumpAndSettle();
      expect(
        find.text('The store could not be opened. Please try again.'),
        findsOneWidget,
      );
      await tester.tap(find.text('Rate app'));
      await tester.pumpAndSettle();
      await shown;

      if (platform == 'windows') {
        final url = 'ms-windows-store://review/?ProductId=$destination';
        expect(storeUrls, [url, url]);
      } else {
        final expectedIds = (platform == 'ios' ? destination : null, null);
        expect(storeIds, [expectedIds, expectedIds]);
      }
      expect(events.map((event) => event['event_type']), [
        'rate_app_tapped',
        'store_handoff_failed',
        'rate_app_tapped',
        'store_handoff_completed',
      ]);
      expect(events.map((event) => event['event_id']).toSet(), hasLength(4));
      expect(
        events.every((event) => (event['occurred_at'] as String).endsWith('Z')),
        isTrue,
      );
      expect(find.byType(AlertDialog), findsNothing);
    });
  }

  testWidgets('holds a claim when the route changes during the check', (
    tester,
  ) async {
    final claim = Completer<ReviewClaim?>();
    var checks = 0;
    final prompt = ReviewPrompt(
      platform: 'ios',
      isActive: () => true,
      claim: () {
        checks++;
        return claim.future;
      },
      recordEvent: (_, _) async {},
    );
    final context = await _screen(tester);
    final first = prompt.maybePrompt(context);
    final navigator = Navigator.of(context);
    unawaited(
      navigator.push<void>(
        MaterialPageRoute(
          builder: (_) => const Scaffold(body: Text('Another screen')),
        ),
      ),
    );
    await tester.pumpAndSettle();
    claim.complete(
      const ReviewClaim(
        requestId: _requestId,
        platform: 'ios',
        destination: '123456789',
      ),
    );
    await first;
    expect(find.byType(AlertDialog), findsNothing);
    navigator.pop();
    await tester.pumpAndSettle();

    final second = prompt.maybePrompt(context);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(checks, 1);
    await tester.tap(find.text('Remind me later'));
    await tester.pumpAndSettle();
    await second;
  });
}

Future<BuildContext> _screen(WidgetTester tester) async {
  await tester.pumpWidget(
    const MaterialApp(home: Scaffold(body: Text('Host screen'))),
  );
  return tester.element(find.text('Host screen'));
}
