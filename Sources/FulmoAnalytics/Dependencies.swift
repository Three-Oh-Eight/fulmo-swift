import Foundation
import Security
import os

/// The SDK log. Never interpolate an ip, user agent, sid, tid or token into it (contract 6.4).
let fulmoLog = Logger(subsystem: "eu.fulmo.analytics", category: "FulmoAnalytics")

/// Holds the install id (`tid`).
protocol SecureStore: Sendable {
  func readInstallID() -> String?
  func writeInstallID(_ value: String) throws
  func deleteInstallID()
}

/// Holds the on-disk queue.
protocol QueueStore: Sendable {
  /// Returns `nil` when no queue was ever written (a fresh install).
  func load() throws -> QueueSnapshot?
  func save(_ snapshot: QueueSnapshot) throws
}

/// The device clock in Unix milliseconds.
protocol FulmoClock: Sendable {
  func nowMilliseconds() -> Int64
}

/// A cryptographically secure random source.
protocol RandomSource: Sendable {
  func bytes(count: Int) -> [UInt8]
  /// A value in `0..<1`, used for backoff jitter.
  func unitInterval() -> Double
}

/// A status code, lowercased header names and the body.
struct HTTPResponse: Sendable {
  var status: Int
  var headers: [String: String]
  var body: Data
}

protocol HTTPTransport: Sendable {
  func send(_ request: URLRequest) async throws -> HTTPResponse
}

enum FulmoStorageError: Error {
  case keychain(OSStatus)
  case noStorageDirectory
}

/// Keychain storage, `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, never synced.
struct KeychainStore: SecureStore {
  let service: String
  let account = "install-id"

  private var baseQuery: [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
      kSecUseDataProtectionKeychain as String: true,
    ]
  }

  func readInstallID() -> String? {
    var query = baseQuery
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    guard status == errSecSuccess, let data = result as? Data else { return nil }
    return String(data: data, encoding: .utf8)
  }

  func writeInstallID(_ value: String) throws {
    deleteInstallID()
    var query = baseQuery
    query[kSecValueData as String] = Data(value.utf8)
    query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    query[kSecAttrSynchronizable as String] = false
    let status = SecItemAdd(query as CFDictionary, nil)
    guard status == errSecSuccess else { throw FulmoStorageError.keychain(status) }
  }

  func deleteInstallID() {
    _ = SecItemDelete(baseQuery as CFDictionary)
  }
}

/// A JSON file in Application Support, in a directory excluded from backup.
struct FileQueueStore: QueueStore {
  func load() throws -> QueueSnapshot? {
    let url = try fileURL(creatingDirectory: false)
    guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else {
      return nil
    }
    return try JSONDecoder().decode(QueueSnapshot.self, from: Data(contentsOf: url))
  }

  func save(_ snapshot: QueueSnapshot) throws {
    let url = try fileURL(creatingDirectory: true)
    let data = try JSONEncoder().encode(snapshot)
    #if os(iOS)
      try data.write(
        to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    #else
      try data.write(to: url, options: [.atomic])
    #endif
  }

  private func fileURL(creatingDirectory: Bool) throws -> URL {
    let base = try FileManager.default.url(
      for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
    var directory = base.appending(path: "FulmoAnalytics", directoryHint: .isDirectory)
    if let bundleID = Bundle.main.bundleIdentifier {
      directory = base.appending(path: bundleID, directoryHint: .isDirectory)
        .appending(path: "FulmoAnalytics", directoryHint: .isDirectory)
    }
    if creatingDirectory {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      try directory.setResourceValues(values)
    }
    return directory.appending(path: "queue.json", directoryHint: .notDirectory)
  }
}

struct SystemClock: FulmoClock {
  func nowMilliseconds() -> Int64 {
    Int64((Date().timeIntervalSince1970 * 1000).rounded())
  }
}

/// `SystemRandomNumberGenerator` is a CSPRNG on Apple platforms (`arc4random_buf`).
struct SystemRandomSource: RandomSource {
  func bytes(count: Int) -> [UInt8] {
    var generator = SystemRandomNumberGenerator()
    return (0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
  }

  func unitInterval() -> Double {
    Double.random(in: 0..<1)
  }
}

/// An ephemeral session: no cookies, no cache, 30 s timeout, the SDK's own User-Agent.
struct URLSessionTransport: HTTPTransport {
  let session: URLSession

  init(userAgent: String) {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpCookieStorage = nil
    configuration.httpShouldSetCookies = false
    configuration.urlCache = nil
    configuration.timeoutIntervalForRequest = 30
    configuration.httpAdditionalHeaders = ["User-Agent": userAgent]
    session = URLSession(configuration: configuration)
  }

  func send(_ request: URLRequest) async throws -> HTTPResponse {
    let (data, response) = try await session.data(for: request)
    guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
    var headers: [String: String] = [:]
    for (key, value) in http.allHeaderFields {
      if let key = key as? String, let value = value as? String {
        headers[key.lowercased()] = value
      }
    }
    return HTTPResponse(status: http.statusCode, headers: headers, body: data)
  }
}

/// Everything the SDK touches outside itself, so tests can inject fakes.
struct FulmoEnvironment: Sendable {
  var device: DeviceSnapshot?
  var secureStore: any SecureStore
  var queueStore: any QueueStore
  var clock: any FulmoClock
  var random: any RandomSource
  var transport: (any HTTPTransport)?
  var autoFlush: Bool
  var usesBackgroundTask: Bool
  var debugAssertions: Bool
  /// Replaces ``DeviceSnapshot/current()`` when `device` is `nil`; tests use it to hold
  /// `configure` at its suspension point.
  var deviceProvider: (@Sendable () async -> DeviceSnapshot)? = nil

  static func live(debugAssertions: Bool) -> FulmoEnvironment {
    FulmoEnvironment(
      device: nil,
      secureStore: KeychainStore(service: "eu.fulmo.analytics"),
      queueStore: FileQueueStore(),
      clock: SystemClock(),
      random: SystemRandomSource(),
      transport: nil,
      autoFlush: true,
      usesBackgroundTask: true,
      debugAssertions: debugAssertions
    )
  }
}
