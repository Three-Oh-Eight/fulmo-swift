import Foundation

/// Why a screen path was refused (contract section 4).
enum PathViolation: String, Sendable, Equatable {
  case tooLong = "longer than 256 characters"
  case malformed = "not lowercase /segment form (1 to 8 segments, each starting with a letter)"
  case identifierSegment = "a segment looks like an id or hash"
}

/// Enforces both screen path rules of contract section 4.
enum PathValidator {
  static let maxLength = 256
  static let maxSegments = 8
  static let maxSegmentLength = 48

  static func violation(for path: String) -> PathViolation? {
    if path == "/" { return nil }
    let bytes = Array(path.utf8)
    guard bytes.count <= maxLength else { return .tooLong }
    guard bytes.first == UInt8(ascii: "/") else { return .malformed }
    let segments = bytes.dropFirst().split(
      separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
    guard (1...maxSegments).contains(segments.count) else { return .malformed }
    for segment in segments where !isValidSegment(segment) {
      return .malformed
    }
    for segment in segments where looksLikeIdentifier(segment) {
      return .identifierSegment
    }
    return nil
  }

  private static func isValidSegment(_ segment: ArraySlice<UInt8>) -> Bool {
    guard (1...maxSegmentLength).contains(segment.count), let first = segment.first,
      isLowerLetter(first)
    else { return false }
    return segment.allSatisfy { byte in
      isLowerLetter(byte) || isDigit(byte) || byte == UInt8(ascii: "_") || byte == UInt8(ascii: "-")
    }
  }

  private static func looksLikeIdentifier(_ segment: ArraySlice<UInt8>) -> Bool {
    guard segment.count >= 8 else { return false }
    return segment.allSatisfy { byte in
      (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(byte) || isDigit(byte)
        || byte == UInt8(ascii: "_") || byte == UInt8(ascii: "-")
    }
  }

  private static func isLowerLetter(_ byte: UInt8) -> Bool {
    (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
  }

  private static func isDigit(_ byte: UInt8) -> Bool {
    (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
  }
}

/// Field rules of contract section 2 applied before an event is queued.
enum InputRules {
  static let appOpen = "app_open"
  /// Names the SDK refuses from `event(_:props:)`: track.js category events and the reserved `app_open`.
  static let reservedEventNames: Set<String> = [
    "outbound_click", "download_click", "scroll_depth", appOpen,
  ]
  static let maxProps = 20
  static let maxPropStringLength = 1000
  static let maxTitleLength = 128

  static func matches(_ value: String, _ pattern: String) -> Bool {
    value.range(of: pattern, options: .regularExpression) != nil
  }

  static func isValidEventName(_ name: String) -> Bool {
    matches(name, #"\A[A-Za-z0-9_.-]{1,255}\z"#)
  }

  static func isValidPropKey(_ key: String) -> Bool {
    matches(key, #"\A[A-Za-z0-9_.-]{1,100}\z"#)
  }

  /// Strips control characters and cuts at 128; an empty result means no title.
  static func title(_ raw: String?) -> String? {
    guard let raw else { return nil }
    let scalars = raw.unicodeScalars.filter { $0.properties.generalCategory != .control }
    let trimmed = String(String.UnicodeScalarView(scalars)).trimmingCharacters(
      in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    return cut(trimmed, to: maxTitleLength)
  }

  /// Applies `EventBuilder::evt()`'s caps: bad props skipped, excess cut, strings cut at 1000.
  static func props(_ raw: [String: FulmoValue]) -> [String: FulmoValue] {
    var result: [String: FulmoValue] = [:]
    for key in raw.keys.sorted() where isValidPropKey(key) {
      guard result.count < maxProps, let value = raw[key] else { break }
      switch value {
      case .string(let string): result[key] = .string(cut(string, to: maxPropStringLength))
      case .double(let double) where !double.isFinite: continue
      default: result[key] = value
      }
    }
    return result
  }

  /// Keeps only the allowed ASCII characters, cut at `maxLength`, falling back when empty.
  static func token(_ raw: String?, allowed: String, maxLength: Int, fallback: String) -> String {
    let allowedSet = Set(allowed)
    let kept = String(
      (raw ?? "").filter { $0.isASCII && allowedSet.contains($0) }.prefix(maxLength))
    return kept.isEmpty ? fallback : kept
  }

  static let alphanumerics = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"

  static func appName(_ raw: String) -> String {
    token(raw, allowed: alphanumerics + "._-", maxLength: 64, fallback: "App")
  }

  static func version(_ raw: String?) -> String {
    token(raw, allowed: alphanumerics + ".+_-", maxLength: 32, fallback: "0")
  }

  static func build(_ raw: String?) -> String {
    token(raw, allowed: alphanumerics + "._-", maxLength: 32, fallback: "0")
  }

  private static func cut(_ value: String, to length: Int) -> String {
    let scalars = value.unicodeScalars
    guard scalars.count > length else { return value }
    return String(String.UnicodeScalarView(scalars.prefix(length)))
  }
}

/// Random identifiers of contract section 6.3.
enum Identifiers {
  private static let digits = Array("0123456789abcdef".utf8)

  static func hex(_ bytes: [UInt8]) -> String {
    var out: [UInt8] = []
    out.reserveCapacity(bytes.count * 2)
    for byte in bytes {
      out.append(digits[Int(byte >> 4)])
      out.append(digits[Int(byte & 0x0f)])
    }
    return String(decoding: out, as: UTF8.self)
  }

  /// Eight CSPRNG bytes as 16 lowercase hex characters.
  static func installID(using random: any RandomSource) -> String {
    hex(exactly(8, from: random))
  }

  /// A lowercase UUID version 4.
  static func uuidV4(using random: any RandomSource) -> String {
    var bytes = exactly(16, from: random)
    bytes[6] = (bytes[6] & 0x0f) | 0x40
    bytes[8] = (bytes[8] & 0x3f) | 0x80
    let chars = Array(hex(bytes))
    let groups = [0..<8, 8..<12, 12..<16, 16..<20, 20..<32]
    return groups.map { String(chars[$0]) }.joined(separator: "-")
  }

  private static func exactly(_ count: Int, from random: any RandomSource) -> [UInt8] {
    var bytes = Array(random.bytes(count: count).prefix(count))
    while bytes.count < count {
      bytes.append(contentsOf: random.bytes(count: count - bytes.count).prefix(count - bytes.count))
    }
    return bytes
  }
}
