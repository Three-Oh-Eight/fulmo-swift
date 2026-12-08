import Foundation
import Testing

@testable import FulmoAnalytics

@Suite("Calls before configure")
struct PreConfigureTests {
  @Test("a screen made while configure is suspended is kept, and calls replay in order")
  func screenDuringConfigure() async throws {
    let harness = try await Harness.make(configured: false)
    let gate = Gate()
    let configuring = Task { try await harness.configure(deviceGate: gate) }
    await gate.waitUntilEntered()
    await harness.analytics.screen(path: "/rides/detail")
    await harness.analytics.event("before_grant")
    await harness.analytics.setConsent(analytics: true)
    await harness.analytics.event("ride_saved")
    #expect(await harness.analytics.configuration == nil)
    await gate.release()
    try await configuring.value
    #expect(await harness.analytics.deferred.isEmpty)
    #expect(await harness.analytics.analyticsConsent)
    await harness.analytics.flush()
    let requests = harness.transport.requests
    #expect(requests.count == 2)
    let anonymous = try events(try #require(requests.first))
    #expect(anonymous.count == 1)
    #expect(anonymous.first?["path"] as? String == "/rides/detail")
    #expect(anonymous.first?["sid"] == nil)
    // The custom event before the grant is skipped under the consent rules at replay time.
    let identified = try events(try #require(requests.last))
    let names = identified.compactMap { ($0["evt"] as? [String: Any])?["name"] as? String }
    #expect(names == ["app_open", "ride_saved"])
  }

  @Test("the pre-configure buffer holds 50 calls and keeps the oldest")
  func bufferCap() async throws {
    let harness = try await Harness.make(configured: false)
    for index in 0..<60 {
      await harness.analytics.screen(path: "/screen-\(index)")
    }
    await harness.analytics.setConsent(analytics: true)
    #expect(await harness.analytics.deferred.count == 50)
    try await harness.configure()
    let pending = await harness.analytics.pending
    #expect(pending.first?.event.path == "/screen-0")
    #expect(pending.filter { $0.event.type == .pageView }.count == 49)
    #expect(await harness.analytics.analyticsConsent)
  }
}

@Suite("Background flush")
struct BackgroundFlushTests {
  @Test("the background flush waits for the in-flight send, then drains")
  func waitsForInFlightSend() async throws {
    let harness = try await Harness.make()
    await harness.analytics.screen(path: "/rides/detail")
    let gate = Gate()
    harness.transport.hold(at: gate)
    let manual = Task { await harness.analytics.flush() }
    await gate.waitUntilEntered()
    await harness.analytics.setConsent(analytics: true)
    await harness.analytics.screen(path: "/rides/list")
    let analytics = harness.analytics
    let transport = harness.transport
    let background = Task { () -> (requests: Int, drained: Bool) in
      await analytics.appDidEnterBackground()
      let requests = transport.requests.count
      let pendingEmpty = await analytics.pending.isEmpty
      let sealedEmpty = await analytics.sealed == nil
      return (requests, pendingEmpty && sealedEmpty)
    }
    for _ in 0..<50 { await Task.yield() }
    await gate.release()
    let result = await background.value
    await manual.value
    #expect(result.requests == 2)
    #expect(result.drained)
    #expect(await harness.analytics.flushTask == nil)
  }
}
