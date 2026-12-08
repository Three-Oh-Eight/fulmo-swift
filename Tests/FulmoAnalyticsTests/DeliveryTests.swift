import Foundation
import Testing

@testable import FulmoAnalytics

@Suite("Queue and batching")
struct QueueTests {
  @Test("batches hold at most 50 events")
  func batchesOfFifty() async throws {
    let harness = try await Harness.make()
    for _ in 0..<120 {
      await harness.analytics.screen(path: "/rides/detail")
    }
    await harness.analytics.flush()
    let requests = harness.transport.requests
    #expect(try requests.map { try events($0).count } == [50, 50, 20])
    #expect(await harness.analytics.pending.isEmpty)
    #expect(await harness.analytics.sealed == nil)
    let ids = requests.compactMap { $0.value(forHTTPHeaderField: "X-Fulmo-Batch-Id") }
    #expect(Set(ids).count == 3)
    #expect(ids.allSatisfy { InputRules.matches($0, uuidV4Pattern) })
  }

  @Test("a consent change splits batches; one claim per batch")
  func consentSplit() async throws {
    let harness = try await Harness.make()
    for _ in 0..<3 {
      await harness.analytics.screen(path: "/")
    }
    await harness.analytics.setConsent(analytics: true)
    await harness.analytics.screen(path: "/rides/detail")
    await harness.analytics.screen(path: "/rides/list")
    await harness.analytics.flush()
    let requests = harness.transport.requests
    #expect(requests.count == 2)
    let first = try bodyJSON(requests[0])
    let second = try bodyJSON(requests[1])
    #expect(first["consent"] == nil)
    #expect((first["events"] as? [Any])?.count == 3)
    let consent = try #require(second["consent"] as? [String: Int])
    #expect(consent == ["v": 3, "a": 1, "sd": 0, "om": 0, "dl": 0, "utm": 0, "mk": 0, "rec": 0])
    #expect((second["events"] as? [Any])?.count == 3)
  }

  @Test("the queue is capped at 500, oldest dropped first")
  func cap() async throws {
    let harness = try await Harness.make()
    for _ in 0..<510 {
      await harness.analytics.screen(path: "/")
      harness.clock.advance(1)
    }
    let pending = await harness.analytics.pending
    #expect(pending.count == 500)
    #expect(pending.first?.event.ts == Harness.start + 10)
  }

  @Test("events older than 55 minutes are deleted unsent")
  func ageLimit() async throws {
    let harness = try await Harness.make()
    await harness.analytics.screen(path: "/old")
    harness.clock.advance(56 * 60 * 1000)
    await harness.analytics.screen(path: "/new")
    await harness.analytics.flush()
    let requests = harness.transport.requests
    #expect(requests.count == 1)
    let sent = try events(try #require(requests.first))
    #expect(sent.count == 1)
    #expect(sent.first?["path"] as? String == "/new")
  }

  @Test("no token keeps the queue and sends nothing")
  func noToken() async throws {
    let harness = try await Harness.make(tokens: [nil])
    await harness.analytics.screen(path: "/")
    await harness.analytics.screen(path: "/rides")
    await harness.analytics.flush()
    #expect(harness.transport.requests.isEmpty)
    #expect(await harness.analytics.pending.count == 2)
    #expect(await harness.analytics.sealed == nil)
  }

  @Test("requiresToken false sends without Authorization")
  func noTokenRequired() async throws {
    let harness = try await Harness.make(tokens: [nil], requiresToken: false)
    await harness.analytics.screen(path: "/")
    await harness.analytics.flush()
    let request = try #require(harness.transport.requests.first)
    #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
  }
}

@Suite("Response handling")
struct ResponseTests {
  @Test("202 deletes the batch and sends the contract headers")
  func accepted() async throws {
    let harness = try await Harness.make()
    await harness.analytics.screen(path: "/rides/detail", title: "Ride detail")
    harness.transport.respond(202)
    await harness.analytics.flush()
    let request = try #require(harness.transport.requests.first)
    #expect(request.httpMethod == "POST")
    #expect(request.url?.absoluteString == "https://example.com/fulmo/app")
    #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
    #expect(request.value(forHTTPHeaderField: "User-Agent") == "Dialed/2.3.0 (iOS 26.1; iPhone)")
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer token-a")
    #expect(request.timeoutInterval == 30)
    #expect(await harness.analytics.sealed == nil)
    #expect(await harness.analytics.pending.isEmpty)
    #expect(harness.queue.saved?.sealed == nil)
  }

  @Test("other 4xx drop the batch without backoff", arguments: [400, 413, 415, 422, 418])
  func dropped(status: Int) async throws {
    let harness = try await Harness.make()
    await harness.analytics.screen(path: "/")
    harness.transport.respond(status)
    await harness.analytics.flush()
    #expect(harness.transport.requests.count == 1)
    #expect(await harness.analytics.sealed == nil)
    #expect(await harness.analytics.pending.isEmpty)
    #expect(await harness.analytics.nextAttemptAt == 0)
    #expect(await harness.analytics.pausedUntil == 0)
  }

  @Test("401 keeps the batch and retries once with a new token")
  func unauthorizedRetry() async throws {
    let harness = try await Harness.make(tokens: ["token-a", "token-b"])
    await harness.analytics.screen(path: "/")
    harness.transport.respond(401)
    harness.transport.respond(202)
    await harness.analytics.flush()
    let requests = harness.transport.requests
    #expect(requests.count == 2)
    #expect(
      requests.map { $0.value(forHTTPHeaderField: "Authorization") } == [
        "Bearer token-a", "Bearer token-b",
      ])
    let ids = requests.map { $0.value(forHTTPHeaderField: "X-Fulmo-Batch-Id") }
    #expect(ids[0] == ids[1])
    #expect(await harness.analytics.sealed == nil)
  }

  @Test("401/403 with the same token keep the batch and back off", arguments: [401, 403])
  func unauthorizedSameToken(status: Int) async throws {
    let harness = try await Harness.make(tokens: ["token-a"])
    await harness.analytics.screen(path: "/")
    harness.transport.respond(status)
    await harness.analytics.flush()
    #expect(harness.transport.requests.count == 1)
    #expect(await harness.tokens.calls == 2)
    #expect(await harness.analytics.sealed?.events.count == 1)
    // attempt 0: random 0.5 * min(300, 2 * 2^0) s = 1 s
    #expect(await harness.analytics.nextAttemptAt == Harness.start + 1000)
    #expect(await harness.analytics.backoffAttempt == 1)
  }

  @Test("401 with a constant token is not retried until the backoff has passed")
  func unauthorizedConstantTokenWaits() async throws {
    let harness = try await Harness.make(tokens: ["token-a"])
    await harness.analytics.screen(path: "/")
    harness.transport.respond(401)
    harness.transport.respond(401)
    await harness.analytics.flush()
    #expect(harness.transport.requests.count == 1)
    // The next flush inside the backoff window sends nothing.
    harness.clock.advance(999)
    await harness.analytics.flush()
    #expect(harness.transport.requests.count == 1)
    harness.clock.advance(1)
    await harness.analytics.flush()
    #expect(harness.transport.requests.count == 2)
    // attempt 1: 0.5 * 4 s = 2 s, counted from the second attempt.
    #expect(await harness.analytics.nextAttemptAt == Harness.start + 1000 + 2000)
    #expect(await harness.analytics.backoffAttempt == 2)
    #expect(await harness.analytics.sealed?.events.count == 1)
  }

  @Test("403 retries once immediately with a new token")
  func forbiddenNewToken() async throws {
    let harness = try await Harness.make(tokens: ["token-a", "token-b"])
    await harness.analytics.screen(path: "/")
    harness.transport.respond(403)
    harness.transport.respond(202)
    await harness.analytics.flush()
    #expect(
      harness.transport.requests.map { $0.value(forHTTPHeaderField: "Authorization") } == [
        "Bearer token-a", "Bearer token-b",
      ])
    #expect(await harness.analytics.sealed == nil)
    #expect(await harness.analytics.nextAttemptAt == 0)
  }

  @Test("a 401 on the retry with the new token backs off")
  func unauthorizedTwice() async throws {
    let harness = try await Harness.make(tokens: ["token-a", "token-b"])
    await harness.analytics.screen(path: "/")
    harness.transport.respond(401)
    harness.transport.respond(401)
    await harness.analytics.flush()
    #expect(harness.transport.requests.count == 2)
    #expect(await harness.analytics.sealed?.events.count == 1)
    #expect(await harness.analytics.nextAttemptAt == Harness.start + 1000)
  }

  @Test("the backoff after a 401 resets on a 2xx")
  func unauthorizedBackoffResets() async throws {
    let harness = try await Harness.make(tokens: ["token-a"])
    await harness.analytics.screen(path: "/")
    harness.transport.respond(401)
    harness.transport.respond(401)
    harness.transport.respond(202)
    await harness.analytics.flush()
    harness.clock.advance(1000)
    await harness.analytics.flush()
    #expect(await harness.analytics.backoffAttempt == 2)
    harness.clock.advance(2000)
    await harness.analytics.flush()
    #expect(harness.transport.requests.count == 3)
    #expect(await harness.analytics.sealed == nil)
    #expect(await harness.analytics.backoffAttempt == 0)
    #expect(await harness.analytics.nextAttemptAt == 0)
    // A later batch goes out on the next flush without waiting.
    await harness.analytics.screen(path: "/rides")
    await harness.analytics.flush()
    #expect(harness.transport.requests.count == 4)
  }

  @Test("404 drops the batch and pauses sending for one hour")
  func notFound() async throws {
    let harness = try await Harness.make()
    await harness.analytics.screen(path: "/")
    harness.transport.respond(404)
    await harness.analytics.flush()
    #expect(await harness.analytics.sealed == nil)
    #expect(await harness.analytics.pausedUntil == Harness.start + 3_600_000)
    await harness.analytics.screen(path: "/rides")
    await harness.analytics.flush()
    await harness.analytics.appDidEnterBackground()
    #expect(harness.transport.requests.count == 1)
    harness.clock.advance(3_600_001)
    // The paused screen is now past the 55 minute limit; record a fresh one.
    await harness.analytics.screen(path: "/rides")
    await harness.analytics.flush()
    #expect(harness.transport.requests.count == 2)
  }

  @Test("429 waits Retry-After plus up to 10 % jitter")
  func retryAfter() async throws {
    let harness = try await Harness.make()
    await harness.analytics.screen(path: "/")
    harness.transport.respond(429, headers: ["retry-after": "10"])
    await harness.analytics.flush()
    #expect(await harness.analytics.nextAttemptAt == Harness.start + 10_500)
    #expect(await harness.analytics.sealed != nil)
    await harness.analytics.flush()
    #expect(harness.transport.requests.count == 1)
    harness.clock.advance(10_500)
    await harness.analytics.flush()
    #expect(harness.transport.requests.count == 2)
  }

  @Test("429 without Retry-After backs off exponentially")
  func throttledWithoutHeader() async throws {
    let harness = try await Harness.make()
    await harness.analytics.screen(path: "/")
    harness.transport.respond(429)
    await harness.analytics.flush()
    #expect(await harness.analytics.nextAttemptAt == Harness.start + 1000)
  }

  @Test("5xx backs off with full jitter; the batch id is stable and sent_at fresh")
  func serverErrorBackoff() async throws {
    let harness = try await Harness.make()
    await harness.analytics.screen(path: "/")
    harness.transport.respond(503)
    harness.transport.respond(500)
    harness.transport.respond(202)
    await harness.analytics.flush()
    // attempt 0: random 0.5 * min(300, 2 * 2^0) s = 1 s
    #expect(await harness.analytics.nextAttemptAt == Harness.start + 1000)
    harness.clock.advance(1000)
    await harness.analytics.flush()
    // attempt 1: 0.5 * 4 s = 2 s
    #expect(await harness.analytics.nextAttemptAt == Harness.start + 1000 + 2000)
    harness.clock.advance(2000)
    await harness.analytics.flush()
    let requests = harness.transport.requests
    #expect(requests.count == 3)
    let ids = Set(requests.compactMap { $0.value(forHTTPHeaderField: "X-Fulmo-Batch-Id") })
    #expect(ids.count == 1)
    let sentAt = try requests.map { try bodyJSON($0)["sent_at"] as? Int64 }
    #expect(sentAt == [Harness.start, Harness.start + 1000, Harness.start + 3000])
    #expect(await harness.analytics.backoffAttempt == 0)
    #expect(await harness.analytics.sealed == nil)
  }

  @Test("the backoff is capped at 5 minutes")
  func backoffCap() async throws {
    let harness = try await Harness.make(unit: 0.999)
    await harness.analytics.screen(path: "/")
    for _ in 0..<12 {
      harness.transport.respond(500)
      await harness.analytics.appDidEnterBackground()
    }
    let delay = await harness.analytics.nextAttemptAt - Harness.start
    #expect(delay <= 300_000)
    #expect(delay > 290_000)
  }

  @Test("a transport error keeps the batch and backs off")
  func transportError() async throws {
    let harness = try await Harness.make()
    await harness.analytics.screen(path: "/")
    harness.transport.fail()
    await harness.analytics.flush()
    #expect(await harness.analytics.sealed != nil)
    #expect(await harness.analytics.nextAttemptAt == Harness.start + 1000)
  }

  @Test("the move to the background does not wait for the backoff")
  func backgroundBypassesBackoff() async throws {
    let harness = try await Harness.make()
    await harness.analytics.screen(path: "/")
    harness.transport.respond(500)
    await harness.analytics.flush()
    await harness.analytics.flush()
    #expect(harness.transport.requests.count == 1)
    await harness.analytics.appDidEnterBackground()
    #expect(harness.transport.requests.count == 2)
    #expect(await harness.analytics.sealed == nil)
  }
}
