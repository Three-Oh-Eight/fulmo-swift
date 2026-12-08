import Foundation
import Testing

@testable import FulmoAnalytics

@Suite("Wire encoding")
struct EncodingTests {
  static let example91 = """
    {
      "sent_at": 1796040002000,
      "app": {"platform": "ios", "name": "Dialed", "version": "2.3.0", "build": "412", "os": "iOS 26.1", "device": "mobile", "lang": "nl", "tz": "Europe/Amsterdam"},
      "consent": {"v": 3, "a": 1, "sd": 0, "om": 0, "dl": 0, "utm": 0, "mk": 0, "rec": 0},
      "events": [
        {"type": "event", "ts": 1796039990000, "path": "/", "evt": {"name": "app_open", "props": {"cold": true}}, "sid": "0b7e3c1a-5d2f-4e8a-9b6c-1f2e3d4c5b6a", "tid": "a3f09c41d27e6b85"},
        {"type": "page_view", "ts": 1796039991000, "path": "/rides/detail", "title": "Ride detail", "sid": "0b7e3c1a-5d2f-4e8a-9b6c-1f2e3d4c5b6a", "tid": "a3f09c41d27e6b85"}
      ]
    }
    """

  @Test("the body matches contract example 9.1 field for field")
  func example() throws {
    let sid = "0b7e3c1a-5d2f-4e8a-9b6c-1f2e3d4c5b6a"
    let tid = "a3f09c41d27e6b85"
    let body = BatchBody(
      sentAt: 1_796_040_002_000,
      app: Harness.device.appInfo(name: "Dialed"),
      consent: .granted(version: 3),
      events: [
        WireEvent(
          type: .event, ts: 1_796_039_990_000, path: "/",
          evt: EventPayload(name: "app_open", props: ["cold": true]), sid: sid, tid: tid),
        WireEvent(
          type: .pageView, ts: 1_796_039_991_000, path: "/rides/detail", title: "Ride detail",
          sid: sid, tid: tid),
      ]
    )
    let encoded = try JSONSerialization.jsonObject(with: try body.encoded())
    let expected = try JSONSerialization.jsonObject(with: Data(Self.example91.utf8))
    let lhs = try #require(encoded as? NSDictionary)
    let rhs = try #require(expected as? NSDictionary)
    #expect(lhs == rhs)
    #expect(String(decoding: try body.encoded(), as: UTF8.self).contains(#""path":"/""#))
  }

  @Test("tier 0 bodies carry no consent, sid or tid")
  func tierZeroBody() throws {
    let body = BatchBody(
      sentAt: 1, app: Harness.device.appInfo(name: "Dialed"), consent: nil,
      events: [WireEvent(type: .pageView, ts: 1, path: "/")])
    let object = try #require(
      try JSONSerialization.jsonObject(with: try body.encoded()) as? [String: Any])
    #expect(object["consent"] == nil)
    let event = try #require((object["events"] as? [[String: Any]])?.first)
    #expect(Set(event.keys) == ["type", "ts", "path"])
  }

  @Test("gzip is a valid RFC 1952 stream")
  func gzipStream() throws {
    #expect(Gzip.crc32(Data("123456789".utf8)) == 0xcbf4_3926)
    let input = Data(String(repeating: "fulmo ", count: 500).utf8)
    let compressed = try #require(Gzip.compress(input))
    #expect(Array(compressed.prefix(3)) == [0x1f, 0x8b, 0x08])
    #expect(try gunzip(compressed) == input)
    let trailer = Array(compressed.suffix(8))
    let crc = trailer[0..<4].enumerated().reduce(UInt32(0)) {
      $0 | UInt32($1.element) << (8 * $1.offset)
    }
    #expect(crc == Gzip.crc32(input))
  }

  @Test("bodies up to 1 KiB are plain, larger ones gzipped")
  func gzipThreshold() async throws {
    let harness = try await Harness.make()
    await harness.analytics.screen(path: "/")
    await harness.analytics.flush()
    for _ in 0..<30 {
      await harness.analytics.screen(path: "/rides/detail", title: "Ride detail")
    }
    await harness.analytics.flush()
    let requests = harness.transport.requests
    #expect(requests.count == 2)
    #expect(requests[0].value(forHTTPHeaderField: "Content-Encoding") == nil)
    #expect((requests[0].httpBody?.count ?? 0) <= 1024)
    #expect(requests[1].value(forHTTPHeaderField: "Content-Encoding") == "gzip")
    #expect(try bodyData(requests[1]).count > 1024)
    #expect(try events(requests[1]).count == 30)
  }
}
