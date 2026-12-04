## Unreleased

- Add SDK-managed store review prompts on iOS, macOS, and Android with durable
  tap and handoff event delivery.

- Rename the named log-label parameter to `action` on all logging methods.

## 0.1.0 - 2026-11-29

- Preserve queued logs across offline, rate-limited, and daily-quota periods.
- Pause quota-blocked delivery until the server-provided UTC reset without
  creating rapid retry loops.
- Add installation authentication with secure token storage and revocation-safe
  behavior on supported native platforms.
- Add project-scoped event IDs and retry-safe batch delivery.
- Report privacy-safe, cumulative queue loss caused during quota pauses.
- Isolate permanently invalid events in a bounded, payload-free dead-letter
  summary so later logs can continue delivery.
- Expose `deliveryStatus` and `deliveryStates` for optional host diagnostics.
- Distinguish customer plan quotas from ordinary and emergency rate limits.
- Report application, device, and operating-system versions.

## 0.0.1

- Initial package scaffold.
