import Foundation
import Testing

@testable import FulmoAnalytics

/// Captures the exact requests the SDK sends and pins them as wire fixtures, which
/// laravel-fulmo replays against the real `POST /fulmo/app` endpoint.
///
/// `FULMO_WRITE_FIXTURES=1 swift test --filter WireFixture` rewrites the fixtures; without it the
/// captured requests must match the stored ones, ignoring `ts`, `sent_at`, ids and the batch id.
@Suite("Wire fixtures", .serialized)
struct WireFixtureTests {
  static let fixtureDirectory = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .appendingPathComponent("Fixtures/wire", isDirectory: true)

  static var writing: Bool { ProcessInfo.processInfo.environment["FULMO_WRITE_FIXTURES"] == "1" }

  static let uuidV4 = #"\A[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z"#
  static let installID = #"\A[0-9a-f]{16}\z"#
  static let userAgent =
    #"\A[A-Za-z0-9._-]{1,64}/[0-9A-Za-z.+_-]{1,32} \((iOS|iPadOS) [0-9]{1,3}(\.[0-9]{1,3}){0,2}; (iPhone|iPad)\)\z"#

  @Test("tier 1: consent, a screen and a custom event")
  func tierOne() async throws {
    let harness = try await Harness.make()
    await harness.analytics.setConsent(analytics: true)
    harness.clock.advance(1000)
    await harness.analytics.screen(path: "/rides/detail", title: "Ride detail")
    harness.clock.advance(1000)
    await harness.analytics.event("ride_saved", props: ["count": 2, "ok": true])
    harness.clock.advance(1000)
    await harness.analytics.flush()

    let request = try #require(harness.transport.requests.only)
    try assertWire(request, identified: true, gzip: false)
    let sent = try events(request)
    #expect(sent.map { $0["type"] as? String } == ["event", "page_view", "event"])
    #expect(try bodyJSON(request)["consent"] != nil)
    try check(request, name: "tier1")
  }

  @Test("tier 0: no consent, a screen and a custom event")
  func tierZero() async throws {
    let harness = try await Harness.make()
    await harness.analytics.screen(path: "/garage")
    harness.clock.advance(1000)
    await harness.analytics.event("x")
    harness.clock.advance(1000)
    await harness.analytics.flush()

    let request = try #require(harness.transport.requests.only)
    try assertWire(request, identified: false, gzip: false)
    #expect(try bodyJSON(request)["consent"] == nil)
    try check(request, name: "tier0")
  }

  @Test("a batch over 1 KiB is gzipped")
  func gzipped() async throws {
    let harness = try await Harness.make()
    await harness.analytics.setConsent(analytics: true)
    let screens = [
      ("/rides", "Rides"), ("/rides/detail", "Ride detail"), ("/rides/map", "Ride map"),
      ("/garage", "Garage"), ("/bikes/setup", "Bike setup"), ("/bikes/setup/edit", "Edit setup"),
      ("/service", "Service"), ("/service/new", "New service"), ("/settings", "Settings"),
      ("/settings/account", "Account"), ("/onboarding/step-2", "Onboarding"),
    ]
    for (path, title) in screens {
      harness.clock.advance(500)
      await harness.analytics.screen(path: path, title: title)
    }
    harness.clock.advance(500)
    await harness.analytics.event("setup_shared", props: ["fork": "rear", "psi": 62.5])
    harness.clock.advance(1000)
    await harness.analytics.flush()

    let request = try #require(harness.transport.requests.only)
    try assertWire(request, identified: true, gzip: true)
    #expect(try events(request).count == screens.count + 2)
    try check(request, name: "gzip")
  }

  // MARK: - Wire assertions

  private func assertWire(_ request: URLRequest, identified: Bool, gzip: Bool) throws {
    #expect(request.httpMethod == "POST")
    #expect(request.url?.path == "/fulmo/app")
    let headers = try #require(request.allHTTPHeaderFields)
    var expectedNames: Set = [
      "Content-Type", "Accept", "User-Agent", "X-Fulmo-Batch-Id", "Authorization",
    ]
    if gzip { expectedNames.insert("Content-Encoding") }
    #expect(Set(headers.keys) == expectedNames)
    #expect(headers["Content-Type"] == "application/json")
    #expect(headers["Accept"] == "application/json")
    #expect(headers["Authorization"] == "Bearer token-a")
    #expect(headers["Content-Encoding"] == (gzip ? "gzip" : nil))
    let agent = try #require(headers["User-Agent"])
    #expect(InputRules.matches(agent, Self.userAgent), "User-Agent \(agent)")
    #expect(agent == "Dialed/2.3.0 (iOS 26.1; iPhone)")
    #expect(InputRules.matches(try #require(headers["X-Fulmo-Batch-Id"]), Self.uuidV4))

    let raw = try #require(request.httpBody)
    if gzip {
      #expect(raw.prefix(3) == Data([0x1f, 0x8b, 0x08]))
      #expect(try bodyData(request).count > FulmoAnalytics.Limits.gzipThreshold)
    }
    let text = String(decoding: try bodyData(request), as: UTF8.self)
    #expect(InputRules.matches(text, #"\A\{.*"sent_at":[0-9]{13}[,}]"#), "sent_at integer ms")

    for event in try events(request) {
      #expect(
        InputRules.matches(try #require(event["ts"] as? NSNumber).stringValue, #"\A[0-9]{13}\z"#))
      if identified {
        #expect(InputRules.matches(try #require(event["sid"] as? String), Self.uuidV4))
        #expect(InputRules.matches(try #require(event["tid"] as? String), Self.installID))
      } else {
        #expect(event["sid"] == nil)
        #expect(event["tid"] == nil)
      }
    }
  }

  // MARK: - Fixtures

  private func fixture(of request: URLRequest, name: String) throws -> [String: Any] {
    let raw = try #require(request.httpBody)
    let gzip = request.value(forHTTPHeaderField: "Content-Encoding") == "gzip"
    let body = try bodyJSON(request)
    return [
      "name": name,
      "method": try #require(request.httpMethod),
      "path": try #require(request.url?.path),
      "headers": try #require(request.allHTTPHeaderFields),
      "body_encoding": gzip ? "base64" : "utf8",
      "body": gzip ? raw.base64EncodedString() : String(decoding: raw, as: UTF8.self),
      "sent_at": try #require(body["sent_at"] as? NSNumber).int64Value,
    ]
  }

  private func check(_ request: URLRequest, name: String) throws {
    let file = Self.fixtureDirectory.appendingPathComponent("\(name).json")
    let captured = try fixture(of: request, name: name)
    if Self.writing {
      try FileManager.default.createDirectory(
        at: Self.fixtureDirectory, withIntermediateDirectories: true)
      let data = try JSONSerialization.data(
        withJSONObject: captured, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
      try (data + Data("\n".utf8)).write(to: file, options: .atomic)
      return
    }
    let stored = try #require(
      try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    #expect(normalized(stored) == normalized(captured), "\(name) drifted from its fixture")
  }

  /// The fixture with volatile values replaced and the body decoded, for comparison.
  private func normalized(_ fixture: [String: Any]) -> NSDictionary {
    var out = fixture
    out.removeValue(forKey: "sent_at")
    if var headers = fixture["headers"] as? [String: String] {
      headers["X-Fulmo-Batch-Id"] = "<uuid>"
      out["headers"] = headers
    }
    let body = fixture["body"] as? String ?? ""
    var data = Data(body.utf8)
    if fixture["body_encoding"] as? String == "base64" {
      data = (Data(base64Encoded: body)).flatMap { try? gunzip($0) } ?? Data()
    }
    if var json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
      json["sent_at"] = "<ms>"
      if let events = json["events"] as? [[String: Any]] {
        json["events"] = events.map { event in
          var event = event
          event["ts"] = "<ms>"
          if event["sid"] != nil { event["sid"] = "<uuid>" }
          if event["tid"] != nil { event["tid"] = "<hex16>" }
          return event
        }
      }
      out["body"] = json
    }
    return out as NSDictionary
  }
}

extension Array {
  fileprivate var only: Element? { count == 1 ? first : nil }
}
