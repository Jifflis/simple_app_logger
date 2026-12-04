# SDK-managed store reviews

The host app calls `SimpleAppLogger.maybePromptForReview(context)` from a
mounted, current Material route while the app is active. The SDK supports
the review flow on iOS, macOS, and Android with installation authentication
and `instances:write`.

The SDK checks for a queued request and opens one dialog at a time. If the
route changes during the claim, the SDK keeps the claimed request in memory
for the next suitable screen in the same SDK session. A missing or failed
claim leaves the host screen usable. The legacy `shouldReview()` polling API
is available to existing clients.

**Rate app** calls the platform's store listing handoff. On iOS and macOS,
the SDK passes the Apple ID returned by the API. On Android the plugin opens
the running app's listing. If the launch throws, the dialog stays open and
shows a retry message. **Not now** dismisses the request. The SDK disables
dialog actions while a launch is in progress.

The SDK adds each tap and handoff outcome to its durable, installation-scoped
request queue before attempting delivery. Events keep their IDs and UTC
timestamps across retries and reconnects. Store rating and review submission
status is unavailable. The API deployment and project store destination must
be in place before rollout.

Acceptance checks cover overlapping calls, dismissal, a route change during
a claim, launch failure and retry, platform store arguments, and preservation
of a rate-limited event across SDK restart. Store opening on a physical iOS
and Android device is verified during host-app rollout.
