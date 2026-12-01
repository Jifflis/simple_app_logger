# Daily log ingestion quotas

**Status:** Release candidate
**Last reviewed:** 2026-11-29
**Companion API specification:**
`app_logger_api/docs/features/retention-price-plans.md`

## Goal

Preserve queued logs safely when App Logger enforces a project's daily accepted
log limit. The SDK distinguishes quota exhaustion from short rate limits,
authentication failures, invalid events, conflicts, and service outages instead
of retrying every unsuccessful batch with the same policy.

The API owns plans, usage, quota boundaries, and reset times. The SDK never
stores authoritative plan limits or calculates a quota day from the device
clock.

## Existing delivery contract

Logs remain in the persistent `pending_logs` Hive queue until the batch endpoint
returns success. Batches contain at most 50 logs and each event has a stable ID.
The API acknowledges duplicates as success, allowing a timed-out request to be
retried safely.

Delivery follows this order:

1. Obtain or refresh an installation credential.
2. Initialize or verify the device record.
3. Retry queued non-log requests.
4. Send queued logs in batches.
5. Delete only batches acknowledged with a successful response.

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

Quota support preserves these invariants:

- Enqueueing remains local-first and does not wait for the network.
- Only an acknowledged event is removed from the queue.
- Event IDs remain stable across every retry and batch resize.
- The queue remains bounded by `maxQueuedLogs`; when full, the documented oldest
  event eviction behavior still applies.
- Provider, plan, and subscription logic never enters the SDK.

## Project-specific storage

Log queues, failed requests, quota pauses, and installation credentials use a
hashed scope derived from the API endpoint, bootstrap key, installation ID, and
authentication mode. Restarting with the same configuration resumes its queue.
Switching projects or rotating a key starts a separate scope and preserves the
previous queue locally. In-flight writes finish under the previous scope before
it closes.

Older releases used shared storage. On upgrade, the previous queue remains
local and the SDK registers a new scoped token. Shared data cannot establish
its original project and stays excluded from automatic delivery. Plan a
controlled drain with the original configuration before upgrading if the
existing queue contains important logs.

## Response classification

Replace the generic non-2xx retry branch in `HttpUtil._flushLogs` with a typed
delivery decision:

| Response | SDK behavior |
|---|---|
| `2xx` | Delete the acknowledged batch and continue |
| `400` validation error | Move the offending batch to a bounded dead-letter record, emit sanitized diagnostics, and continue |
| `401` | Refresh/re-register installation authentication once; retain and pause if recovery fails |
| `403` missing scope or revoked access | Retain the queue, stop automatic delivery, and surface a non-secret diagnostic state |
| `404` missing device | Reinitialize the device and retry once with the same event IDs |
| `409` idempotency race | Retain and retry with bounded exponential backoff |
| `429 daily_log_limit_exceeded` | Retain logs and pause until the server-provided reset |
| `429 emergency_ingestion_limit_exceeded` | Retain logs and honor `Retry-After`; treat it as abuse protection, not a plan-quota pause |
| Other `429` | Retain logs and honor `Retry-After` for the rate-limit window |
| `5xx`, timeout, network error | Retain and use capped exponential backoff |

Unknown or malformed error responses fail safely as retryable unless the HTTP
status is a clearly permanent request error. Never delete a batch merely
because an error body cannot be parsed.

The API's emergency daily ceiling is independent of a plan's accepted-log
allowance. The SDK therefore classifies
`emergency_ingestion_limit_exceeded` as `rateLimited`, does not store a quota
usage date or quota pause ID, and does not attribute queue eviction to a
customer quota incident. Its server-provided retry time may still extend to the
next UTC midnight.

## Daily-limit handling

The API response supplies `error_code`, `remaining`, `retry_after`, and
`resets_at`. The SDK:

1. Prefers a valid `Retry-After` header.
2. Otherwise uses a valid server `resets_at` timestamp.
3. Otherwise tries the positive `retry_after` value from the response body.
4. If none supplies a usable retry time, uses capped exponential backoff
   and emits a malformed-quota diagnostic.
5. Applies a small randomized delay after the reset to avoid a synchronized
   midnight retry spike.
6. Persists the next eligible delivery time so application restarts do not
   resume aggressive retries.

The device clock is used only to schedule a best-effort wake-up. Every later API
response remains authoritative.

If the server reports a positive `remaining` value smaller than the pending
batch, the SDK may immediately retry a prefix no larger than `remaining`, using
the same event IDs. It then pauses the rest. This optimization is optional for
the first compatible release; retaining the complete batch until reset is
correct and simpler.

## Queue and dead-letter behavior

Add persisted delivery metadata separate from log payloads:

```text
next_log_delivery_at
delivery_pause_reason
last_safe_error_code
quota_pause_id
quota_usage_date
quota_loss_summaries (bounded to seven UTC quota pauses)
```

Do not persist response bodies, credentials, API keys, installation tokens, or
raw server diagnostics.

A permanently invalid event must not block every later event forever. Store a
bounded dead-letter summary containing the event ID, safe reason, and timestamp,
then remove the invalid event from the active queue. Provide a diagnostics hook
for the host application. Dead-letter payload retention and maximum count must
be explicit and small; message content is excluded by default.

Authorization failures pause delivery rather than dead-lettering logs because
an owner may restore credentials or scopes. Revoked installations must retain
the existing no-API-key-fallback security behavior.

## Quota loss reporting

When queue capacity removes the oldest log while `delivery_pause_reason` is
`dailyLimitReached`, increment a persisted cumulative counter for the active
quota pause. Generate one random `quota_pause_id` when the pause begins and keep
it stable across restarts and report retries. The API-provided UTC usage date is
stored with it; the SDK does not derive the quota date from local time.

After authentication and connectivity recover, report a privacy-safe cumulative
summary to:

```http
POST /api/installations/ingestion-diagnostics
```

```json
{
  "pause_id": "stable-random-id",
  "usage_date": "2026-11-20",
  "dropped_logs": 142,
  "first_dropped_at": "2026-11-20T18:04:00Z",
  "last_dropped_at": "2026-11-20T22:11:00Z"
}
```

Reports contain no messages, event IDs, device identifiers, credentials, queue
contents, or API response bodies. `dropped_logs` is cumulative for the pause so
the API can idempotently retain the greatest reported value. Reporting uses the
installation token, is independently rate limited, and does not consume log
allowance. Direct API-key mode does not report confirmed loss in the first
release because it lacks a unique authenticated installation identity.

Clear a completed pause report only after the API acknowledges its latest
cumulative value. If new evictions occur before reset, increase and report the
same pause again. Keep a small bounded list of unacknowledged summaries so one
offline day does not overwrite another.

These reports are a lower bound. The SDK cannot report logs lost when an app is
uninstalled, its storage is cleared, the device never reconnects, or the
process is terminated before persisting the counter. Therefore, no report means
"no confirmed SDK-reported drops," not "no logs were lost."

## Public diagnostics

Expose a callback or stream with coarse states:

```dart
enum LogDeliveryState {
  ready,
  delivering,
  rateLimited,
  dailyLimitReached,
  authenticationRequired,
  invalidEvent,
  offline,
}
```

The SDK exposes both `SimpleAppLogger.deliveryStatus` for the current snapshot
and the broadcast `SimpleAppLogger.deliveryStates` stream for changes. Each
`LogDeliveryStatus` contains only `state`, `queuedLogs`, and an optional UTC
`nextRetryAt`.

```dart
final current = SimpleAppLogger.deliveryStatus;
final subscription = SimpleAppLogger.deliveryStates.listen((status) {
  if (status.state == LogDeliveryState.dailyLimitReached) {
    showQuotaMessage(status.queuedLogs, status.nextRetryAt);
  }
});
```

`invalidEvent` is emitted after an individually rejected event is safely moved
out of the active queue; delivery then continues. `authenticationRequired`
covers rejected or insufficient credentials, while `offline` covers transport
and retryable service failures. Restored persisted pauses emit their applicable
rate-limit state during initialization.

For `dailyLimitReached`, include only safe values such as queued count and next
retry time. Diagnostics must not expose credentials, full response bodies, or
log message contents. Applications are not required to show these states to end
users.

## Lifecycle and connectivity

- `flush()` respects a persisted future quota reset and returns without network
  traffic unless explicitly given an internal test override.
- Connectivity changes do not bypass a quota pause.
- Reinitialization reloads the persisted pause before scheduling a flush.
- Changing API base URL, API key, or installation identity clears only pause
  metadata that belongs to the previous delivery identity.
- Queue eviction continues while paused; diagnostics report that bounded local
  storage may discard the oldest logs before reset and increment the active
  pause's persisted loss counter.

## Implementation phases

1. **Complete:** Introduce an internal response parser and typed delivery
   decision with no behavior change for successful requests.
2. **Complete:** Add delta-seconds `Retry-After` support for existing rate-limit
   responses.
3. **Complete:** Persist pause metadata and implement quota-aware scheduling.
   Pause state is scoped by a one-way API-key fingerprint so changing projects
   clears stale scheduling metadata without persisting the credential.
4. **Complete:** Track quota-specific queue evictions with a stable pause ID and
   cumulative persisted counter. Keep at most seven privacy-safe summaries so
   several offline quota days do not overwrite one another.
5. **Complete:** Add idempotent, privacy-safe installation loss reporting.
   Reports use installation authentication only, stay outside the failed-request
   and log queues, and clear locally only after a current cumulative count is
   acknowledged.
6. **Complete:** Add bounded dead-letter handling for permanent `400` and `413`
   failures. Split rejected batches into single-event requests, remove only an
   individually rejected event, and retain at most 25 payload-free summaries.
7. **Complete:** Add the optional public delivery-state diagnostics API with a
   current snapshot and broadcast change stream.
8. **Prepared:** Version `0.1.0`, changelog, public quota documentation, and a
   release checklist are ready. Publishing remains blocked until the package
   license is selected and the release is explicitly approved. Release the
   compatible SDK before API daily-limit enforcement is enabled.
9. Consider adaptive prefix batching only after the basic pause behavior is
   proven in production.

## Testing

- `2xx` deletes exactly the acknowledged keys.
- Daily-limit `429` retains all keys, persists the pause, and makes no request
  before the eligible time.
- Restarting the SDK preserves the quota pause.
- Minute-rate, emergency-ceiling, and plan daily-limit `429` responses retain
  logs; only the plan daily-limit response creates quota pause metadata.
- Valid and malformed `Retry-After` and `resets_at` values fail safely.
- A positive remaining allowance can resize a batch without changing IDs.
- `409`, `5xx`, timeout, and offline states retain logs and back off.
- `400` poison events cannot block later valid logs and do not leak their
  payload through diagnostics.
- `401` retries authentication once; revoked or missing-scope access pauses
  without falling back to an embedded API key.
- Queue capacity eviction remains deterministic during a long quota pause.
- Quota-specific eviction increments a persisted cumulative counter; ordinary
  offline eviction is not mislabeled as quota-caused.
- Repeated loss reports use one pause ID, never decrease the cumulative count,
  and clear only after acknowledgement.
- Loss reports contain no log payload or credential data and do not enter the
  log queue.
- Multiple offline quota days preserve separate bounded pending summaries.
- API-key-only mode does not claim confirmed per-installation loss.
- Concurrent `flush()` calls still share one in-flight operation.
- Fake time tests cover UTC midnight, local DST changes, and clock skew.

## Acceptance criteria

- API quota enforcement cannot cause rapid retry loops.
- No retryable response deletes queued logs or changes event IDs.
- Daily reset scheduling follows server metadata rather than a locally invented
  plan or time zone.
- A permanent invalid event cannot block the complete queue indefinitely.
- Authentication failures preserve the installation-token security boundary.
- Quota pauses survive application restarts and connectivity changes.
- Queue eviction during a quota pause is reported later as a privacy-safe,
  idempotent lower bound when installation authentication is available.
- Missing loss reports are never treated as proof that delivery was complete.
- Existing applications that do not consume diagnostics retain the same public
  logging API.
