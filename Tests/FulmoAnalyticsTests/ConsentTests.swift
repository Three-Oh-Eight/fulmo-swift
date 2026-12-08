import Foundation
import Testing

@testable import FulmoAnalytics

@Suite("Consent and identity")
struct ConsentTests {
  @Test("tier 0 queues screens without sid or tid and creates no Keychain item")
  func tierZero() async throws {
    let harness = try await Harness.make()
    await harness.analytics.screen(path: "/rides/detail", title: "Ride detail")
    await harness.analytics.event("ride_saved")
    let pending = await harness.analytics.pending
    #expect(pending.count == 1)
    #expect(pending.allSatisfy { $0.event.sid == nil && $0.event.tid == nil && $0.consent == nil })
    #expect(harness.secure.writeCount == 0)
    #expect(harness.secure.value == nil)
    #expect(await harness.analytics.sessionID == nil)
    #expect(await harness.analytics.analyticsConsent == false)
  }

  @Test("grant creates a tid, a lowercase UUID v4 sid and app_open")
  func grant() async throws {
    let harness = try await Harness.make()
    await harness.analytics.setConsent(analytics: true)
    await harness.analytics.screen(path: "/rides/detail")
    let tid = try #require(harness.secure.value)
    #expect(InputRules.matches(tid, #"\A[0-9a-f]{16}\z"#))
    let sid = try #require(await harness.analytics.sessionID)
    #expect(InputRules.matches(sid, uuidV4Pattern))
    let pending = await harness.analytics.pending
    #expect(pending.count == 2)
    let open = try #require(pending.first)
    #expect(open.event.type == .event)
    #expect(open.event.path == "/")
    #expect(open.event.evt == EventPayload(name: "app_open", props: ["cold": true]))
    #expect(pending.allSatisfy { $0.event.sid == sid && $0.event.tid == tid })
    #expect(pending.allSatisfy { $0.consent == ConsentClaim(v: 3, a: 1) })
    #expect(await harness.analytics.analyticsConsent)
  }

  @Test("withdrawal deletes the tid, the sid and every identified event")
  func withdrawal() async throws {
    let harness = try await Harness.make()
    await harness.analytics.screen(path: "/")
    await harness.analytics.setConsent(analytics: true)
    await harness.analytics.screen(path: "/rides/detail")
    harness.transport.respond(503)
    await harness.analytics.flush()
    #expect(await harness.analytics.sealed?.consent == nil)
    await harness.analytics.setConsent(analytics: false)
    #expect(harness.secure.value == nil)
    #expect(await harness.analytics.sessionID == nil)
    #expect(await harness.analytics.pending.isEmpty)
    // The sealed tier 0 batch stays; identified events are gone.
    #expect(await harness.analytics.sealed?.events.count == 1)
  }

  @Test("withdrawal also drops a sealed identified batch")
  func withdrawalDropsSealedBatch() async throws {
    let harness = try await Harness.make()
    await harness.analytics.setConsent(analytics: true)
    harness.transport.respond(500)
    await harness.analytics.flush()
    #expect(await harness.analytics.sealed != nil)
    await harness.analytics.setConsent(analytics: false)
    #expect(await harness.analytics.sealed == nil)
    #expect(harness.queue.saved?.sealed == nil)
  }

  @Test("a relaunch keeps the grant and opens a new cold session")
  func relaunch() async throws {
    let first = try await Harness.make()
    await first.analytics.setConsent(analytics: true)
    let firstSid = await first.analytics.sessionID
    let second = try await Harness.make(queue: first.queue, secure: first.secure)
    #expect(await second.analytics.analyticsConsent)
    #expect(await second.analytics.installID == first.secure.value)
    #expect(await second.analytics.sessionID != firstSid)
    #expect(await second.analytics.pending.last?.event.evt?.name == "app_open")
  }

  @Test("a fresh install deletes a Keychain tid left by an earlier install")
  func freshInstall() async throws {
    let secure = FakeSecureStore()
    try secure.writeInstallID("a3f09c41d27e6b85")
    let harness = try await Harness.make(secure: secure)
    #expect(secure.value == nil)
    #expect(await harness.analytics.analyticsConsent == false)
  }

  @Test("a new session after more than 30 minutes in the background")
  func sessionTimeout() async throws {
    let harness = try await Harness.make()
    await harness.analytics.setConsent(analytics: true)
    let firstSid = await harness.analytics.sessionID
    await harness.analytics.appDidEnterBackground()
    harness.clock.advance(29 * 60 * 1000)
    await harness.analytics.appWillEnterForeground()
    #expect(await harness.analytics.sessionID == firstSid)

    await harness.analytics.appDidEnterBackground()
    harness.clock.advance(31 * 60 * 1000)
    await harness.analytics.appWillEnterForeground()
    let secondSid = await harness.analytics.sessionID
    #expect(secondSid != firstSid)
    let open = try #require(await harness.analytics.pending.last)
    #expect(open.event.evt == EventPayload(name: "app_open", props: ["cold": false]))
    #expect(open.event.sid == secondSid)
  }
}
