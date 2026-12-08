# FulmoAnalytics (Swift)

Privacy-first native app analytics for [Fulmo](https://fulmo.io). iOS 17+ (macOS 14+ for tests),
Swift 6 strict concurrency, no third-party dependencies.

The SDK implements the Fulmo app ingest contract v1: events go to your own Laravel backend at
`POST {backend}/fulmo/app`, where `three_oh_eight/laravel-fulmo` validates them, resolves the
consent tier and forwards them to Fulmo. No Fulmo credential ships inside the app binary.

```
your app  --(your own auth)-->  your backend  --(server side)-->  Fulmo
```

## Requirements

- Swift 6, strict concurrency
- iOS 17+ (macOS 14+ compiles and runs the tests)

## What it stores

- Without an analytics grant (tier 0): only queued screen views, no install id, no session id, no
  counter. Custom events are not recorded at all (the backend would discard them).
- With a grant (tier 1+): a random install id (`tid`, 16 hex characters) in the Keychain
  (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, never synced) and a session id (`sid`) in
  memory. Withdrawal deletes both and every queued event carrying them.
- Never IDFA, IDFV, push tokens or anything derived from the user account. No ATT prompt needed.

The queue is a JSON file in Application Support, excluded from backup, capped at 500 events;
events older than 55 minutes are deleted unsent.

## Install

```swift
.package(url: "https://github.com/Three-Oh-Eight/fulmo-swift.git", from: "0.1.1")
```

Add the `FulmoAnalytics` product to your app target. The package ships its own
`PrivacyInfo.xcprivacy` (product interaction and other usage data, analytics purpose, not linked,
no tracking, no required-reason APIs). After the user grants analytics, the SDK stores a random
per-install id (`tid`), declared as device ID, analytics purpose, not linked, not used for tracking.

## Backend

In the host app's Laravel backend, enable the route (`FULMO_APP_ENABLED=true`) and set the guard
in `config/fulmo-forwarder.php`, for example with Passport:

```php
'app' => ['enabled' => true, 'middleware' => ['auth:api', 'throttle:api']],
```

## Integration

```swift
import FulmoAnalytics

@main
struct MyApp: App {
  init() {
    Task {
      await FulmoAnalytics.shared.configure(
        endpoint: URL(string: "https://example.com/fulmo/app")!,
        appName: "MyApp",
        tokenProvider: { await Session.shared.accessToken() }
      )
      // Apply the choice your consent screen stored; nil (no choice yet) means do nothing.
      if let granted = ConsentStore.analyticsChoice {
        await FulmoAnalytics.shared.setConsent(analytics: granted)
      }
      await FulmoAnalytics.shared.startObservingLifecycle()
    }
  }
}
```

1. `configure` once at launch. `appName` must match `[A-Za-z0-9._-]{1,64}`. The token provider is
   called before every attempt and its result is never stored; return `nil` while logged out (the
   queue keeps filling and flushes after login). If your route needs no auth, pass
   `requiresToken: false`.
2. Record screens with template paths, never ids or user input:

   ```swift
   await FulmoAnalytics.shared.screen(path: "/rides/detail", title: "Ride detail")
   ```

   Paths must match `^/$|^(/[a-z][a-z0-9_-]{0,47}){1,8}$` and no segment may look like a hex id
   (`/deadbeef`). Invalid paths are refused with a log line and, in debug builds, an
   `assertionFailure` (disable with `debugAssertions: false`).
3. Custom events (tier 1+ only), attributed to the current screen:

   ```swift
   await FulmoAnalytics.shared.event("ride_saved", props: ["laps": 3, "shared": true])
   ```

   `app_open`, `outbound_click`, `download_click` and `scroll_depth` are reserved.
4. Consent: call `setConsent(analytics:)` from your in-app consent screen. A grant creates the
   install id, a session and an `app_open` event; a withdrawal deletes them.
5. Lifecycle: either `startObservingLifecycle()` (UIApplication notifications), or forward
   SwiftUI's scene phase yourself:

   ```swift
   .onChange(of: scenePhase) { _, phase in
     Task {
       switch phase {
       case .background: await FulmoAnalytics.shared.appDidEnterBackground()
       case .active: await FulmoAnalytics.shared.appWillEnterForeground()
       default: break
       }
     }
   }
   ```

## Delivery

Flushes every 30 seconds in the foreground, at 20 queued events, and on background (inside a
`beginBackgroundTask`). A batch holds up to 50 events with one consent claim, keeps its
`X-Fulmo-Batch-Id` across retries, is gzipped above 1 KiB and sent with a User-Agent like
`MyApp/2.3.0 (iOS 26.1; iPhone)`. One request is in flight at a time. 202 deletes the batch;
400/413/415/422 drop it; 404 drops and pauses for an hour; 429 honours `Retry-After`; 5xx and
transport errors back off exponentially (base 2 s, cap 5 minutes, full jitter).

On 401 or 403 the batch is kept, never dropped. The SDK asks `tokenProvider` once more: a
different token is retried immediately, while the same token (or `nil`, or a second 401/403)
backs off with the same exponential schedule as a 5xx. The backoff resets after the next 2xx,
so an expired token that the host app cannot refresh costs at most one request per backoff
window instead of one per flush.

## Development

```bash
swift build && swift test
swift format --in-place --recursive .
swift format lint --strict --recursive .
```

## License

MIT, see [LICENSE](LICENSE).
