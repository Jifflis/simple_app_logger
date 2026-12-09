# SDK-managed store reviews

The host app calls `SimpleAppLogger.maybePromptForReview(context)` from a
mounted, current Material route while the app is active. The SDK supports
the review flow on iOS, macOS, Android, and Windows with installation
authentication and `instances:write`.

The SDK checks for a queued request and opens one dialog at a time. If the
route changes during the claim, the SDK keeps the claimed request in local
preferences for the next suitable screen. The saved request is scoped to the
SDK delivery configuration and installation. A missing or failed claim
leaves the host screen usable. The legacy `shouldReview()` polling API is
available to existing clients.

## Store handoff

The dashboard configures a destination for each platform. When the user taps
**Rate app**, the SDK opens the destination for the running app's platform.

| Platform | What the SDK opens |
| --- | --- |
| iOS | The App Store write-review link for the Apple ID returned by the API, using `https://apps.apple.com/app/id<APP_STORE_ID>?action=write-review`. |
| macOS | The Mac App Store write-review link for the Apple ID returned by the API, using `macappstore://apps.apple.com/app/id<APP_STORE_ID>?action=write-review`. |
| Android | The running app's Google Play listing through `in_app_review`. The configured Google Play URL enables review requests for Android. The plugin uses the running app's package ID to choose the listing. |
| Windows | The Microsoft Store write-review experience, using `ms-windows-store://review/?ProductId=<PRODUCT_ID>`. The SDK passes the configured product ID to the external launcher. |

The dialog disables both actions during a handoff. If the launcher reports a
failure, the dialog displays a retry message and keeps the saved request. A
successful handoff closes the dialog and clears the saved request.

## Deferral and reporting

**Remind me later** dismisses the dialog for the current SDK session. On the
next app launch, a call to `maybePromptForReview` can display the saved request
offline. The client uses the destination from the saved claim for that prompt.

The SDK queues an info log for each button tap.

| Button | Log message | Action |
| --- | --- | --- |
| **Rate app** | `Tapped Rate app` | `tap_rate_app` |
| **Remind me later** | `Tapped Remind me later` | `defer_app_review` |

The reminder state stays on the device. A deferral log appears in regular
logs and does not add a review history event. The SDK queues rate taps and
handoff outcomes for review history in its installation-scoped request queue. Events keep their IDs and UTC
timestamps across retries and reconnects. Store rating and review submission
status is unavailable. The API deployment and project store destination must
be in place before rollout.

Acceptance checks cover overlapping calls, redisplay after deferral, local
cleanup after a successful handoff, a route change during a claim, launch
failure and retry, platform store arguments, and preservation of a
rate-limited event across SDK restart. Verify the native store opens during
host-app rollout.
