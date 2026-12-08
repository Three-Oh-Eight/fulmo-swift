import Foundation
import Testing

@testable import FulmoAnalytics

final class FakeClock: FulmoClock, @unchecked Sendable {
  private let lock = NSLock()
  private var value: Int64

  init(start: Int64 = 1_796_040_000_000) { value = start }

  func nowMilliseconds() -> Int64 {
    lock.lock()
    defer { lock.unlock() }
    return value
  }

  func advance(_ milliseconds: Int64) {
    lock.lock()
    defer { lock.unlock() }
    value += milliseconds
  }
}

final class FakeRandom: RandomSource, @unchecked Sendable {
  private let lock = NSLock()
  private var counter: UInt8 = 0
  private let unit: Double

  init(unit: Double = 0.5) { self.unit = unit }

  func bytes(count: Int) -> [UInt8] {
    lock.lock()
    defer { lock.unlock() }
    counter &+= 1
    return (0..<count).map { UInt8(truncatingIfNeeded: $0 * 7) ^ counter }
  }

  func unitInterval() -> Double { unit }
}

final class FakeSecureStore: SecureStore, @unchecked Sendable {
  private let lock = NSLock()
  private var stored: String?
  private var writes = 0
  private var deletes = 0

  var value: String? {
    lock.lock()
    defer { lock.unlock() }
    return stored
  }

  var writeCount: Int {
    lock.lock()
    defer { lock.unlock() }
    return writes
  }

  func readInstallID() -> String? { value }

  func writeInstallID(_ value: String) throws {
    lock.lock()
    defer { lock.unlock() }
    stored = value
    writes += 1
  }

  func deleteInstallID() {
    lock.lock()
    defer { lock.unlock() }
    stored = nil
    deletes += 1
  }
}

final class MemoryQueueStore: QueueStore, @unchecked Sendable {
  private let lock = NSLock()
  private var snapshot: QueueSnapshot?

  var saved: QueueSnapshot? {
    lock.lock()
    defer { lock.unlock() }
    return snapshot
  }

  func load() throws -> QueueSnapshot? { saved }

  func save(_ snapshot: QueueSnapshot) throws {
    lock.lock()
    defer { lock.unlock() }
    self.snapshot = snapshot
  }
}

/// Holds whoever calls ``enter()`` until ``release()``; ``waitUntilEntered()`` returns once
/// someone is held.
actor Gate {
  private var entered = false
  private var released = false
  private var enterWaiters: [CheckedContinuation<Void, Never>] = []
  private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

  func enter() async {
    entered = true
    for waiter in enterWaiters { waiter.resume() }
    enterWaiters.removeAll()
    guard !released else { return }
    await withCheckedContinuation { releaseWaiters.append($0) }
  }

  func waitUntilEntered() async {
    guard !entered else { return }
    await withCheckedContinuation { enterWaiters.append($0) }
  }

  func release() {
    released = true
    for waiter in releaseWaiters { waiter.resume() }
    releaseWaiters.removeAll()
  }
}

final class FakeTransport: HTTPTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var script: [Result<HTTPResponse, URLError>] = []
  private var recorded: [URLRequest] = []
  private var nextGate: Gate?

  /// Holds the next send at `gate` before it is recorded and answered.
  func hold(at gate: Gate) {
    lock.lock()
    defer { lock.unlock() }
    nextGate = gate
  }

  private func takeGate() -> Gate? {
    lock.lock()
    defer { lock.unlock() }
    let gate = nextGate
    nextGate = nil
    return gate
  }

  var requests: [URLRequest] {
    lock.lock()
    defer { lock.unlock() }
    return recorded
  }

  func respond(_ status: Int, headers: [String: String] = [:]) {
    lock.lock()
    defer { lock.unlock() }
    script.append(.success(HTTPResponse(status: status, headers: headers, body: Data())))
  }

  func fail() {
    lock.lock()
    defer { lock.unlock() }
    script.append(.failure(URLError(.timedOut)))
  }

  func send(_ request: URLRequest) async throws -> HTTPResponse {
    if let gate = takeGate() {
      await gate.enter()
    }
    return try take(request).get()
  }

  private func take(_ request: URLRequest) -> Result<HTTPResponse, URLError> {
    lock.lock()
    defer { lock.unlock() }
    recorded.append(request)
    guard !script.isEmpty else {
      return .success(HTTPResponse(status: 202, headers: [:], body: Data()))
    }
    return script.removeFirst()
  }
}

actor TokenSequence {
  private var values: [String?]
  private(set) var calls = 0

  init(_ values: [String?]) { self.values = values }

  func next() -> String? {
    calls += 1
    if values.count > 1 { return values.removeFirst() }
    return values.first ?? nil
  }
}

struct Harness {
  static let start: Int64 = 1_796_040_000_000
  static let device = DeviceSnapshot(
    version: "2.3.0", build: "412", osName: "iOS", osVersion: "26.1", deviceClass: .iPhone,
    lang: "nl", tz: "Europe/Amsterdam")

  let analytics: FulmoAnalytics
  let clock: FakeClock
  let random: FakeRandom
  let secure: FakeSecureStore
  let queue: MemoryQueueStore
  let transport: FakeTransport
  let tokens: TokenSequence

  static func make(
    tokens: [String?] = ["token-a"],
    requiresToken: Bool = true,
    unit: Double = 0.5,
    queue: MemoryQueueStore = MemoryQueueStore(),
    secure: FakeSecureStore = FakeSecureStore(),
    configured: Bool = true
  ) async throws -> Harness {
    let harness = Harness(
      analytics: FulmoAnalytics(),
      clock: FakeClock(start: Harness.start),
      random: FakeRandom(unit: unit),
      secure: secure,
      queue: queue,
      transport: FakeTransport(),
      tokens: TokenSequence(tokens)
    )
    if configured {
      try await harness.configure(requiresToken: requiresToken)
    }
    return harness
  }

  /// With `deviceGate`, configuration suspends at the device snapshot until the gate is released.
  func configure(requiresToken: Bool = true, deviceGate: Gate? = nil) async throws {
    let endpoint = try #require(URL(string: "https://example.com/fulmo/app"))
    let tokens = self.tokens
    var deviceProvider: (@Sendable () async -> DeviceSnapshot)?
    if let deviceGate {
      deviceProvider = { @Sendable in
        await deviceGate.enter()
        return Harness.device
      }
    }
    await analytics.configure(
      endpoint: endpoint,
      appName: "Dialed",
      tokenProvider: { await tokens.next() },
      requiresToken: requiresToken,
      consentVersion: 3,
      environment: FulmoEnvironment(
        device: deviceGate == nil ? Harness.device : nil,
        secureStore: secure,
        queueStore: queue,
        clock: clock,
        random: random,
        transport: transport,
        autoFlush: false,
        usesBackgroundTask: false,
        debugAssertions: false,
        deviceProvider: deviceProvider
      )
    )
  }
}

func gunzip(_ data: Data) throws -> Data {
  let raw = Data(data.dropFirst(10).dropLast(8))
  return try (raw as NSData).decompressed(using: .zlib) as Data
}

func bodyData(_ request: URLRequest) throws -> Data {
  let data = try #require(request.httpBody)
  if request.value(forHTTPHeaderField: "Content-Encoding") == "gzip" {
    return try gunzip(data)
  }
  return data
}

func bodyJSON(_ request: URLRequest) throws -> [String: Any] {
  let object = try JSONSerialization.jsonObject(with: try bodyData(request))
  return try #require(object as? [String: Any])
}

func events(_ request: URLRequest) throws -> [[String: Any]] {
  try #require(try bodyJSON(request)["events"] as? [[String: Any]])
}
