import Foundation

/// A property value attached to a custom event.
public enum FulmoValue: Sendable, Equatable, Codable {
  case string(String)
  case int(Int)
  case double(Double)
  case bool(Bool)

  public init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    if let value = try? container.decode(Bool.self) {
      self = .bool(value)
    } else if let value = try? container.decode(Int.self) {
      self = .int(value)
    } else if let value = try? container.decode(Double.self) {
      self = .double(value)
    } else {
      self = .string(try container.decode(String.self))
    }
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .string(let value): try container.encode(value)
    case .int(let value): try container.encode(value)
    case .double(let value): try container.encode(value)
    case .bool(let value): try container.encode(value)
    }
  }
}

extension FulmoValue: ExpressibleByStringLiteral {
  public init(stringLiteral value: String) { self = .string(value) }
}

extension FulmoValue: ExpressibleByIntegerLiteral {
  public init(integerLiteral value: Int) { self = .int(value) }
}

extension FulmoValue: ExpressibleByFloatLiteral {
  public init(floatLiteral value: Double) { self = .double(value) }
}

extension FulmoValue: ExpressibleByBooleanLiteral {
  public init(booleanLiteral value: Bool) { self = .bool(value) }
}

/// The consent claim sent once per batch (contract section 2.3).
struct ConsentClaim: Codable, Sendable, Equatable {
  var v: Int
  var a: Int
  var sd = 0
  var om = 0
  var dl = 0
  var utm = 0
  var mk = 0
  var rec = 0

  static func granted(version: Int) -> ConsentClaim {
    ConsentClaim(v: version, a: 1)
  }
}

/// The batch level `app` object (contract section 2.2).
struct AppInfo: Codable, Sendable, Equatable {
  var platform = "ios"
  var name: String
  var version: String
  var build: String
  var os: String
  var device: String
  var lang: String?
  var tz: String?
}

enum EventType: String, Codable, Sendable {
  case pageView = "page_view"
  case event
}

struct EventPayload: Codable, Sendable, Equatable {
  var name: String
  var props: [String: FulmoValue]?
}

/// One event exactly as it goes over the wire (contract section 2.4).
struct WireEvent: Codable, Sendable, Equatable {
  var type: EventType
  var ts: Int64
  var path: String
  var title: String?
  var evt: EventPayload?
  var sid: String?
  var tid: String?

  var isIdentified: Bool { sid != nil || tid != nil }
}

/// A queued event plus the consent claim it was recorded under.
struct QueuedEvent: Codable, Sendable, Equatable {
  var event: WireEvent
  var consent: ConsentClaim?
}

/// A batch sealed with its `X-Fulmo-Batch-Id`, unchanged until acknowledged or dropped.
struct SealedBatch: Codable, Sendable, Equatable {
  var id: String
  var consent: ConsentClaim?
  var events: [WireEvent]
}

/// The on-disk queue state.
struct QueueSnapshot: Codable, Sendable, Equatable {
  var pending: [QueuedEvent]
  var sealed: SealedBatch?
}

/// The request body (contract section 2).
struct BatchBody: Encodable, Sendable {
  var sentAt: Int64
  var app: AppInfo
  var consent: ConsentClaim?
  var events: [WireEvent]

  enum CodingKeys: String, CodingKey {
    case sentAt = "sent_at"
    case app
    case consent
    case events
  }

  func encoded() throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
    return try encoder.encode(self)
  }
}

/// The optional 202 body, decoded for debug logging only.
struct AcceptedSummary: Decodable {
  struct Rejection: Decodable {
    let i: Int
    let reason: String
  }

  let accepted: Int?
  let discarded: Int?
  let rejected: [Rejection]?
  let rejectedCount: Int?

  enum CodingKeys: String, CodingKey {
    case accepted
    case discarded
    case rejected
    case rejectedCount = "rejected_count"
  }
}
