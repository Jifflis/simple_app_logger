# Daily log ingestion quotas

**Status:** Planned
**Last reviewed:** 2026-11-24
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

Quota support preserves these invariants:

- Enqueueing remains local-first and does not wait for the network.
- Only an acknowledged event is removed from the queue.
- Event IDs remain stable across every retry and batch resize.
- The queue remains bounded by `maxQueuedLogs`; when full, the documented oldest
  event eviction behavior still applies.
- Provider, plan, and subscription logic never enters the SDK.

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
| Other `429` | Retain logs and honor `Retry-After` for the shorter rate-limit window |
| `5xx`, timeout, network error | Retain and use capped exponential backoff |

Unknown or malformed error responses fail safely as retryable unless the HTTP
status is a clearly permanent request error. Never delete a batch merely
because an error body cannot be parsed.

## Daily-limit handling

The API response supplies `error_code`, `remaining`, `retry_after`, and
`resets_at`. The SDK:

1. Prefers a valid `Retry-After` header.
2. Otherwise uses a valid server `resets_at` timestamp.
3. Otherwise uses capped exponential backoff and emits a malformed-quota
   diagnostic.
4. Applies a small randomized delay after the reset to avoid a synchronized
   midnight retry spike.
5. Persists the next eligible delivery time so application restarts do not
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
  storage may discard the oldest logs before reset.

## Implementation phases

1. Introduce an internal response parser and typed delivery decision with no
   behavior change for successful requests.
2. Add `Retry-After` support for existing rate-limit responses.
3. Persist pause metadata and implement quota-aware scheduling.
4. Add bounded dead-letter handling for permanent validation failures.
5. Add the optional public delivery-state diagnostics API.
6. Release the compatible SDK before API daily-limit enforcement is enabled.
7. Consider adaptive prefix batching only after the basic pause behavior is
   proven in production.

## Testing

- `2xx` deletes exactly the acknowledged keys.
- Daily-limit `429` retains all keys, persists the pause, and makes no request
  before the eligible time.
- Restarting the SDK preserves the quota pause.
- Minute-rate `429` and daily-limit `429` use distinct schedules.
- Valid and malformed `Retry-After` and `resets_at` values fail safely.
- A positive remaining allowance can resize a batch without changing IDs.
- `409`, `5xx`, timeout, and offline states retain logs and back off.
- `400` poison events cannot block later valid logs and do not leak their
  payload through diagnostics.
- `401` retries authentication once; revoked or missing-scope access pauses
  without falling back to an embedded API key.
- Queue capacity eviction remains deterministic during a long quota pause.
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
- Existing applications that do not consume diagnostics retain the same public
  logging API.
