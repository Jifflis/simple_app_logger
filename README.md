# Simple App Logger

`simple_app_logger` sends application logs and device metadata to the App
Logger API. It supports durable offline logging, configurable batching,
automatic retries, and short-lived installation authentication.

## Features

- Information, warning, and error logs with optional actions.
- Durable log queue backed by Hive.
- Size-based and time-based batch delivery.
- Automatic retry after network and server failures.
- Automatic recovery when connectivity returns.
- Short-lived installation tokens on Android, iOS, macOS, and Windows.
- Secure installation-token storage.
- Device registration, metadata updates, and custom fields.
- Android, iOS, macOS, Windows, Linux, and web support.

## Installation

For a release available on pub.dev, add the package to your Flutter project.

```bash
flutter pub add simple_app_logger
```

To use a specific Git revision, add this to your app's `pubspec.yaml` and run
`flutter pub get`. Replace `your-tag-or-commit` with a release tag or commit
available in the repository.

```yaml
dependencies:
  simple_app_logger:
    git:
      url: https://github.com/Jifflis/simple_app_logger.git
      ref: your-tag-or-commit
```

The package declares Dart `^3.9.2`. Use a Flutter SDK whose bundled Dart
version and platform toolchains satisfy the package and its dependencies.

Import the public entry point.

```dart
import 'package:simple_app_logger/simple_app_logger.dart';
```

## Get a project API key

1. Sign in to the [App Logger dashboard](https://app.app-logger.com/) and open
   **Projects**. Create a project if you do not have one yet.
2. As the project owner, open **Project settings** using the gear on the project
   card.
3. Select **Generate token** and confirm. The dashboard calls this an **API
   token**. Use its value as the SDK's project API key.
4. Select **Copy token** and store the value securely before closing the dialog.
   The full value is shown only once. **Generated tokens** shows existing
   token records, while their full values cannot be recovered.
5. Pass the copied value to `SimpleAppLogger.init(key: …)`. If you use
   `String.fromEnvironment('APP_LOGGER_API_KEY')` as shown below, supply the
   value with `--dart-define=APP_LOGGER_API_KEY=<your-key>` when building or
   running your Flutter app.

If **Generate token** is disabled because an active token already exists,
use the saved key or coordinate a replacement through **Generated tokens**.
Deactivating a token can interrupt delivery for apps that still use it.

## Backend requirements

This package sends data to the App Logger API at
`https://api.app-logger.com`.

In installation-auth mode the SDK requests a fixed set of installation
scopes. The bootstrap key must grant `installations:issue` and all four
scopes in that request, even if your app calls only the logging methods.

- `installations:issue`
- `devices:write`
- `instances:write`
- `logs:write`
- `custom_fields:write`

In direct API-key mode, use `devices:write` for automatic device registration
and `logs:write` for logs. Add the scope for each optional operation you use,
as shown in the API reference. Direct mode does not need `installations:issue`.

> An API key bundled with a distributed application can be extracted. Use a
> restricted bootstrap key, configure backend rate limits, and revoke a key if
> it is exposed. Supported platforms use short-lived installation tokens after
> bootstrap.

## Basic setup

Initialize Flutter bindings and the logger before using it:

```dart
import 'package:flutter/widgets.dart';
import 'package:simple_app_logger/simple_app_logger.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  await SimpleAppLogger.init(
    key: const String.fromEnvironment('APP_LOGGER_API_KEY'),
  );

  await SimpleAppLogger.info('Application started');
  runApp(const MyApp());
}
```

Initialization prepares local storage first. Authentication and delivery
continue in the background, so an offline application can begin capturing logs
once initialization completes. Call the SDK after awaiting `init()`.
Logging and mutation methods invoked while the SDK is inactive return without
sending. `shouldReview()` returns `false` while inactive, and `getInstanceId()`
requires initialized preferences.

Before sending queued logs, the logger registers the device with
its platform model, application version, and device/OS version. The application
version comes from `package_info_plus` and includes the build number when one is
available (for example, `2.4.1+38`) unless `appVersion` is supplied to
`SimpleAppLogger.init()`.

## Example application

A complete cross-platform sample is available in the [`example`](example/)
directory. Run it with:

```bash
cd example
flutter run --dart-define=APP_LOGGER_API_KEY=your-project-api-key
```

The sample provides controls for logging, flushing, device updates, custom
fields, and review status. Use it to observe delivery and offline
recovery interactively.

## Configuration

```dart
await SimpleAppLogger.init(
  key: 'your-project-api-key',
  batchSize: 25,
  flushInterval: const Duration(seconds: 5),
  maxQueuedLogs: 1000,
  useInstallationAuth: true,
  captureUnhandledError: true,
);
```

| Option | Default | Description |
| --- | --- | --- |
| `key` | Required | Project API key used for bootstrap or direct authentication. |
| `batchSize` | `25` | Logs per request. Must be between 1 and 50. |
| `flushInterval` | 5 seconds | Positive delay used to schedule an ordinary flush. Network, authentication, and server pauses can extend delivery time. |
| `maxQueuedLogs` | `1000` | Maximum locally queued logs. Must be at least `batchSize`. |
| `appVersion` | Detected automatically | Version and build number used for installation registration and `X-App-Version`. |
| `useInstallationAuth` | `true` | Enables installation tokens on supported platforms. |
| `captureUnhandledError` | `false` | Captures Flutter framework errors and uncaught root-isolate Dart errors. |
| `apiLog` | `null` | Optional callback for formatted HTTP request and response diagnostics. |

Set `appVersion` explicitly when tests, custom build systems, or the backend
version allowlist require a specific value. Valid backend versions contain
letters, numbers, `.`, `_`, `+`, or `-` and are at most 50 characters.
When overriding a release version, include its build number explicitly, such
as `appVersion: '2.4.1+38'`.

## Public API reference

All entries below are static members of `SimpleAppLogger`, exported through
`package:simple_app_logger/simple_app_logger.dart`. HTTP success and local
completion are distinct. A `Future<void>` from a log or metadata method
provides no server receipt or delivery ID.

| Member | Result and behavior | Scope used by API calls |
| --- | --- | --- |
| `init({required String key, ...})` | `Future<void>`. Opens scoped storage and starts background recovery. See [configuration](#configuration). | `installations:issue` for installation registration and `devices:write` for device initialization. |
| `info(String message, {String action = ''})` | `Future<void>`. Queues an informational event. | `logs:write` |
| `warning(String message, {String action = ''})` | `Future<void>`. Queues a warning event. | `logs:write` |
| `error(String message, {String action = ''})` | `Future<void>`. Queues an error event. | `logs:write` |
| `recordUnhandledError(Object error, StackTrace stack, {String action = 'zone_crash'})` | `Future<void>`. Queues the error and stack as an error event. | `logs:write` |
| `getInstanceId()` | `String`. Reads or creates the local installation identifier after initialization. | None |
| `updateDevice(Map<String, dynamic> body)` | `Future<void>`. Attempts an update for this installation's device. | `devices:write` |
| `setCustomField({required String fieldName, required String value, String type = 'text'})` | `Future<void>`. Sets a custom-field value for this installation. | `custom_fields:write` |
| `shouldReview()` | `Future<bool>`. Consumes a matching review marker and returns whether the API found one. | `instances:write` |
| `flush()` | `Future<void>`. Attempts pending work for the active destination. | Scopes required by pending requests. |
| `dispose()` | `Future<void>`. Stops background work, attempts a final log flush, and closes this SDK's storage handles. | Scopes required by the final flush. |
| `deliveryStatus` | `LogDeliveryStatus`. Reads the latest local delivery snapshot. | None |
| `deliveryStates` | `Stream<LogDeliveryStatus>`. Broadcasts changes. Read `deliveryStatus` separately for the current value. | None |
| `isInit` | `bool`. Reports whether the SDK is initialized. Local readiness does not establish connectivity or server authorization. | None |
| `apiKey` | `String`. The key assigned during initialization. Configure it through `init()`. Keep this value out of app logs and support tickets. | None |

## Logging

```dart
await SimpleAppLogger.info('Checkout screen opened');

await SimpleAppLogger.warning(
  'Checkout response was slow',
  action: 'checkout',
);

await SimpleAppLogger.error(
  'Payment request failed',
  action: 'payments',
);
```

Every log contains a unique event ID, the persistent application instance ID,
the UTC event time, message, and level. Use a non-empty message. You can omit
`action:` on every logging method. When omitted, `info`, `warning`, and `error`
use an empty string, and `recordUnhandledError` uses `zone_crash`. If you supply
an action, keep it to at most 100 characters. Retries keep the original event ID.

Await a logging method to finish enqueueing while the SDK is active. Use
`flush()` for an immediate delivery attempt. For confirmation that an event
reached the API, check the dashboard.

### Unhandled errors

Enable automatic capture for Flutter framework errors and uncaught root-isolate
errors:

```dart
await SimpleAppLogger.init(
  key: 'your-project-api-key',
  captureUnhandledError: true,
);
```

Framework errors use `unhandled_error`. Uncaught root-isolate Dart errors
use `uncaught_crash`. Forward errors from an application-owned zone with
`recordUnhandledError(error, stack)`, which defaults to `zone_crash`.
Use these actions for the dashboard's **Unhandled errors** filter. The method
also accepts a custom action if the report belongs in a different category.

```dart
import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:simple_app_logger/simple_app_logger.dart';

void main() {
  runZonedGuarded(() async {
    WidgetsFlutterBinding.ensureInitialized();
    await SimpleAppLogger.init(
      key: 'your-project-api-key',
      captureUnhandledError: true,
    );
    runApp(const MyApp());
  }, (error, stack) {
    SimpleAppLogger.recordUnhandledError(error, stack);
  });
}
```

The SDK forwards errors to handlers that were installed before initialization.
Native process crashes and forced termination cannot be captured reliably by
Dart error handlers.

## Batching and offline behavior

Logs are written to a persistent Hive queue and sent to
`POST /api/logs/batch` when:

- The queue reaches `batchSize`.
- `flushInterval` elapses.
- Connectivity returns.
- `SimpleAppLogger.flush()` is called.

Delivery follows this order:

1. Obtain or refresh an installation credential.
2. Initialize or verify the device record.
3. Retry queued non-log requests.
4. Send queued logs in batches.
5. Delete only batches acknowledged with a successful response.

Network exceptions, timeouts, and retryable responses leave logs in the queue.
Retries use capped exponential backoff. For a batch rejected with HTTP 400 or
413, the SDK retries one event at a time. It removes permanently rejected
entries from the active queue and records a bounded local summary with the
event ID, reason, and time.

If `maxQueuedLogs` is reached, the oldest logs are permanently removed before
newer logs are added. This keeps storage bounded and favors recent events.
Increase the limit if the application may remain offline for long periods.

The SDK sends the action in the API payload’s `tag` field. The batch endpoint
receives this structure.

```json
{
  "logs": [
    {
      "id": "unique-event-id",
      "instance_id": "installation-instance-id",
      "actual_log_time": "2026-08-23T01:02:03.000Z",
      "message": "Application started",
      "level": "info",
      "tag": "lifecycle"
    }
  ]
}
```

The backend treats `id` as a project-scoped idempotency key, so retrying an
acknowledged event does not create a duplicate log.

### Switching project keys

Await `SimpleAppLogger.init()` before sending events under a new key. Each
key has its own persistent queue and installation credentials. Logs queued
under a previous key stay with that key, including when it is rotated.
Versions that used shared storage may leave older logs on the device. Upgrade
after draining the old queue under its original configuration if those logs
must be delivered.

### Delivery status and daily quotas

The API can pause delivery when a batch exceeds the project's remaining daily
allowance. The SDK prefers a valid `Retry-After` header, then the server's
`resets_at` timestamp, then `retry_after` from the response body. The API sends
the reset as a UTC instant for the project's quota window. The SDK saves the
pause across restarts and keeps queued logs subject to `maxQueuedLogs`.

Read the current snapshot and subscribe to changes.

```dart
final current = SimpleAppLogger.deliveryStatus;
final subscription = SimpleAppLogger.deliveryStates.listen((status) {
  if (status.state == LogDeliveryState.dailyLimitReached) {
    showQuotaNotice(status.queuedLogs, status.nextRetryAt?.toLocal());
  }
});

// Cancel the subscription when the host widget or service closes.
await subscription.cancel();
```

`LogDeliveryStatus` exposes only the coarse state, queued-log count, and an
optional retry time. It never exposes log contents or credentials. Ordinary
rate limits and the API emergency ceiling use `rateLimited`; only
`daily_log_limit_exceeded` enters `dailyLimitReached` and contributes to
quota-pause loss diagnostics.

| Delivery state | Meaning |
| --- | --- |
| `ready` | No delivery pause or failure is currently reported. This can be the initial state. |
| `delivering` | A flush is sending or draining queued logs. |
| `rateLimited` | The server asked the SDK to pause for an ordinary rate limit or emergency ingestion ceiling. |
| `dailyLimitReached` | The server paused the batch because it would exceed the plan's daily log allowance. |
| `authenticationRequired` | The SDK cannot deliver with the current credentials or authorization. |
| `invalidEvent` | The server permanently rejected an event. The SDK records a local dead-letter summary and removes the event from delivery. |
| `offline` | Delivery is temporarily unavailable. Network and retryable API errors can both produce this state. |

`queuedLogs` is the current scope's local log count and excludes queued
metadata requests. `nextRetryAt` is optional. Convert it to local time before
displaying it. A scheduled retry is a best-effort wake-up and depends on app
execution and connectivity.

### Quota loss diagnostics

During a daily-plan pause the SDK tracks evictions caused by a full local
queue. Compatible installation-auth clients can send a cumulative report with
a pause ID, quota date, dropped count, and first and last drop timestamps.
The report excludes the dropped messages. A server rejection can delay
delivery without losing logs. Confirmed drops are a lower bound because
installations can go offline or lose local storage before reporting.

## Authentication

### Installation authentication

Android, iOS, macOS, and Windows use installation authentication by default:

1. The API key registers the installation through
   `POST /api/installations/register`.
2. The backend returns a short-lived installation token.
3. The token is stored using platform secure storage.
4. Ingestion uses `Authorization: Installation <token>` and `X-App-Version`.
5. The package refreshes the token before expiration.

Only one registration or refresh runs at a time, even when several events
trigger delivery concurrently. If authentication fails while offline, queued
logs stay on the device and authentication is attempted later. A revoked
installation does not fall back to the API key because that would bypass
revocation.

### Direct API-key authentication

Linux and web currently use `Authorization: ApiKey <project-api-key>`.
Installation authentication can be disabled explicitly on any platform:

```dart
await SimpleAppLogger.init(
  key: 'your-project-api-key',
  useInstallationAuth: false,
);
```

## Platform setup

### Android

Use the Android minimum SDK and build toolchain required by your resolved
Flutter plugins. Avoid restoring secure-storage shared preferences from Android
backup because restored values may not match the device Keystore key. Follow
the `flutter_secure_storage` Android backup guidance in the host application.

### iOS

Installation tokens use the iOS Keychain. No additional package-specific setup
is required.

### macOS

No Keychain Sharing entitlement is required with the default configuration.
Installation credentials are stored in the app's private Keychain. A sandboxed
macOS app needs outbound network access to reach App Logger. Enable Keychain
Sharing only for an explicitly configured shared access group, which requires
signing with an Apple development or distribution certificate.

If Keychain persistence is unavailable at runtime, the current process can use
an in-memory token, but it may register again after restart.

### Windows

No additional configuration is required for the secure-storage `read`,
`write`, and `delete` operations used by this package.

### Linux

Linux currently uses direct API-key authentication. Hive uses the application
documents directory for durable queues.

### Web

Web currently uses direct API-key authentication and stores queues in IndexedDB.
Browser credentials are accessible to the user and can be exposed by
cross-site scripting, so use a tightly scoped key and strict backend limits.

## Device and application metadata

The package automatically registers the persistent `instance_id`, reported
device identifier when available, device name and model, platform, application
version, and UTC initialization time.

The reported device identifier can be unavailable. On web the SDK relies on
its own installation ID. The installation ID is generated locally and kept in
app preferences. Clearing that storage can replace the ID. An installation ID
can be sent to separate projects, where the API scopes the device record.

Call `getInstanceId()` after `init()`.

```dart
final instanceId = SimpleAppLogger.getInstanceId();
```

## Update device metadata

```dart
await SimpleAppLogger.updateDevice({
  'name': 'Jeffrey’s MacBook',
  'language': 'en',
  'app_version': '2.4.1',
});
```

Supported backend fields include `device_id`, `name`, `model`, `platform`,
`language`, `app_version`, and `device_version`. The SDK sends the map to
`PUT /api/devices/{instance_id}`. Updating `app_version` here changes stored
device metadata. To change the version used in installation authentication,
supply `appVersion` to `init()`.

## Custom fields

```dart
await SimpleAppLogger.setCustomField(
  fieldName: 'subscription_plan',
  value: 'premium',
);

await SimpleAppLogger.setCustomField(
  fieldName: 'account_age',
  value: '120',
  type: 'number',
);
```

Use `text`, `number`, `date`, `email`, or `boolean` for `type`. Pass
`value` as a string even for numbers and booleans. The API creates a field
definition for a new name and stores the value on the current installation.
Later calls update the value and keep the existing definition's type. The
device must already be registered in the project.

## Review status

```dart
final shouldPromptForReview = await SimpleAppLogger.shouldReview();

if (shouldPromptForReview) {
  // Show the application's review prompt.
}
```

`shouldReview()` calls `GET /api/instances/{instance_id}`. When the API finds
a pending review marker, it deletes that marker and returns `Record found`.
The SDK then returns `true`. Call it when the host app is ready to act on a
one-time prompt. It returns `false` for a missing marker, inactive SDK,
authorization error, or failed request.

## Flush and lifecycle handling

Call `flush()` when entering a lifecycle state where the application may soon
stop receiving execution time:

```dart
class LoggerLifecycleObserver extends WidgetsBindingObserver {
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      SimpleAppLogger.flush();
    }
  }
}
```

`flush()` attempts authentication, device initialization, failed-request
delivery, and log delivery. A flush can finish with logs still queued because
the app is offline, the server requested a pause, or background execution
ended. Standard SDK calls do not guarantee delivery before the OS terminates
the app.

Call `dispose()` only when the logger will no longer be used in the process:

```dart
await SimpleAppLogger.dispose();
```

Disposal cancels connectivity monitoring, attempts a final flush, stops batch
timers, restores previously installed error handlers, and closes the
authentication HTTP client and this SDK's queue boxes. Unsent entries remain
on disk in their current scope. To resume logging, await `init()` again.

## Failure behavior

| Condition | Behavior |
| --- | --- |
| Application starts offline | Local logging works; authentication and delivery wait. |
| Installation token is near expiration | The token is refreshed before sending. |
| Installation request returns `401` | Authentication is renewed and the request is retried once. |
| Installation is revoked | Delivery stops without API-key fallback; logs remain local. |
| Device is missing on the backend | Device initialization runs before the next log flush. |
| Network timeout or server error | Data stays queued and retries with backoff. |
| Queue reaches `maxQueuedLogs` | Oldest logs are discarded as new logs arrive. |
| Invalid logger configuration | `init()` throws an `ArgumentError`. |

### Metadata write failures

`updateDevice()` and `setCustomField()` attempt a write
immediately. Network failures and transient responses can enter a separate
persistent failed-request queue that recovery replays before queued logs.
Initial HTTP 4xx responses are not placed in that queue. These methods return
`Future<void>`, so use API diagnostics or verify the data in the dashboard
when you need to diagnose a rejected write. In particular, a device update
issued before device registration may need to be sent again.

### Data handling and diagnostics

The SDK stores pending log messages and failed-request bodies locally. Pass
only the data needed for diagnosis. Avoid passwords, tokens, and sensitive
personal data in log messages, stack traces, and custom field values. The
installation token uses the platform's secure storage on supported platforms.

`apiLog` formats request and response diagnostics and redacts recognized
credential keys. Message text, identifiers, and other payload data can still
appear in diagnostic output. Keep the callback scoped to a trusted diagnostic
channel and leave it unset in ordinary production builds.

## Recommended production configuration

```dart
await SimpleAppLogger.init(
  key: const String.fromEnvironment('APP_LOGGER_API_KEY'),
  batchSize: 25,
  flushInterval: const Duration(seconds: 5),
  maxQueuedLogs: 5000,
  useInstallationAuth: true,
);
```

Configure the backend to restrict bootstrap-key scopes, enforce rate limits,
optionally allowlist application versions, monitor rejected ingestion, and
revoke compromised keys or installations promptly.

## Troubleshooting

### Logs remain queued

Confirm that:

- The API key is active and has the required scopes.
- The backend supports the current platform and application version.
- Device initialization succeeds.
- `POST /api/logs/batch` is deployed and its migration is applied.
- The application can reach `https://api.app-logger.com`.

### Installation registration returns `403`

Check the bootstrap key's `installations:issue` scope and all five
installation scopes listed under [backend requirements](#backend-requirements).
Some scope or version validation failures return HTTP 400.

### Installation registration returns `409`

The installation was revoked. Restore or replace it through backend
administration; the SDK intentionally does not bypass revocation.

### macOS repeatedly registers after restart

Verify that Keychain access is available to the application and that the app's
bundle identifier has not changed. If the application explicitly uses a shared
Keychain access group, verify its signing certificate and Keychain Sharing
entitlement, then rebuild the host application.

### Batches are rejected

Keep `batchSize` at or below 50 and verify that the backend expects the
`{"logs": [...]}` request shape documented above.

## License

This SDK is available under the [MIT License](LICENSE).
