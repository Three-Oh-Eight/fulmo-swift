import Foundation
import Testing

@testable import FulmoAnalytics

let uuidV4Pattern = #"\A[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z"#

@Suite("Screen paths")
struct PathValidatorTests {
  static let accepted = [
    "/",
    "/rides/detail",
    "/bikes/setup/edit",
    "/settings/account",
    "/onboarding/step-2",
    "/feed",
    "/abcdefg1",
    "/a/b/c/d/e/f/g/h",
    "/a" + String(repeating: "x", count: 47),
  ]

  static let malformed = [
    "",
    "rides",
    "/rides/",
    "//",
    "/rides/8412",
    "/Rides",
    "/settings/account?tab=email",
    "/users/jan@example.nl",
    "/search/enduro tyres",
    "/page.html",
    "/caf\u{e9}",
    "/a/b/c/d/e/f/g/h/i",
    "/a" + String(repeating: "b", count: 48),
    "/_x",
  ]

  static let identifiers = [
    "/deadbeef",
    "/abcdef12",
    "/bikes/af2a9c1e-0000-4000-8000-000000000000/setup",
    "/facade-bed",
  ]

  @Test("accepts template paths", arguments: accepted)
  func accepts(path: String) {
    #expect(PathValidator.violation(for: path) == nil)
  }

  @Test("rejects malformed paths (rule 1)", arguments: malformed)
  func rejectsMalformed(path: String) {
    #expect(PathValidator.violation(for: path) == .malformed)
  }

  @Test("rejects identifier shaped segments (rule 2)", arguments: identifiers)
  func rejectsIdentifiers(path: String) {
    #expect(PathValidator.violation(for: path) == .identifierSegment)
  }

  @Test("rejects paths over 256 characters")
  func rejectsLongPaths() {
    let segment = "/" + String(repeating: "a", count: 40)
    let path = String(repeating: segment, count: 7)
    #expect(path.count > 256)
    #expect(PathValidator.violation(for: path) == .tooLong)
  }

  @Test("an invalid path is not queued")
  func invalidPathNotQueued() async throws {
    let harness = try await Harness.make()
    await harness.analytics.screen(path: "/rides/8412")
    #expect(await harness.analytics.pending.isEmpty)
  }
}

@Suite("Input rules")
struct InputRulesTests {
  @Test("props are capped, cut and filtered")
  func props() {
    var raw: [String: FulmoValue] = ["bad key": "x", "nan": .double(.nan)]
    for index in 0..<25 {
      raw[String(format: "k%02d", index)] = .int(index)
    }
    raw["k00"] = .string(String(repeating: "x", count: 1200))
    let cleaned = InputRules.props(raw)
    #expect(cleaned.count == 20)
    #expect(cleaned["bad key"] == nil)
    #expect(cleaned["nan"] == nil)
    #expect(cleaned["k00"] == .string(String(repeating: "x", count: 1000)))
  }

  @Test("titles lose control characters and are cut at 128")
  func titles() {
    #expect(InputRules.title("Ride\u{0007} detail") == "Ride detail")
    #expect(InputRules.title(String(repeating: "t", count: 200))?.count == 128)
    #expect(InputRules.title("  ") == nil)
  }

  @Test("ids are lowercase: tid 16 hex, sid and batch id strict UUID v4")
  func identifiers() {
    let random = SystemRandomSource()
    for _ in 0..<50 {
      let tid = Identifiers.installID(using: random)
      #expect(InputRules.matches(tid, #"\A[0-9a-f]{16}\z"#))
      let uuid = Identifiers.uuidV4(using: random)
      #expect(InputRules.matches(uuid, uuidV4Pattern))
      #expect(uuid == uuid.lowercased())
    }
  }

  @Test("User-Agent has one product token and one comment")
  func userAgent() {
    #expect(Harness.device.userAgent(appName: "Dialed") == "Dialed/2.3.0 (iOS 26.1; iPhone)")
    var pad = Harness.device
    pad.osName = "iPadOS"
    pad.deviceClass = .iPad
    #expect(pad.userAgent(appName: "Dialed") == "Dialed/2.3.0 (iPadOS 26.1; iPad)")
    #expect(pad.deviceKind == "tablet")
  }
}
