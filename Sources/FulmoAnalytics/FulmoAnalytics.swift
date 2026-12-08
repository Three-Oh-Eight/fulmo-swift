import Foundation
import os

#if canImport(UIKit)
  import UIKit
#endif

/// Privacy-first native app analytics for Fulmo, per the app ingest contract v1.
///
/// Events go to the host app's own backend (`POST {backend}/fulmo/app`), which forwards them to
/// Fulmo. Without an analytics grant nothing identifying is stored on the device.
public actor FulmoAnalytics {
  /// The shared instance.
  public static let shared = FulmoAnalytics()

  enum Limits {
    static let queueCap = 500
    static let maxEventAgeMs: Int64 = 55 * 60 * 1000
    static let batchSize = 50
    static let flushThreshold = 20
    static let flushInterval: Duration = .seconds(30)
    static let sessionTimeoutMs: Int64 = 30 * 60 * 1000
    static let gzipThreshold = 1024
    static let requestTimeout: TimeInterval = 30
    static let backoffBaseSeconds = 2.0
    static let backoffCapSeconds = 300.0
    static let retryAfterJitter = 0.1
    static let notFoundPauseMs: Int64 = 60 * 60 * 1000
    static let maxBatchesPerFlush = 20
    static let preConfigureBuffer = 50
  }

  /// A public call made before ``configure(endpoint:appName:tokenProvider:requiresToken:consentVersion:debugAssertions:)``
  /// finished; replayed in order once it has.
  enum DeferredCall: Sendable {
    case screen(path: String, title: String?)
    case event(name: String, props: [String: FulmoValue])
    case consent(granted: Bool)

    var isConsent: Bool {
      if case .consent = self { return true }
      return false
    }
  }

  enum FlushTrigger: Sendable {
    case manual
    case timer
    case threshold
    case background
  }

  enum DeliveryOutcome: Sendable {
    case delivered
    case dropped
    case kept
  }

  struct Configuration: Sendable {
    let endpoint: URL
    let appName: String
    let tokenProvider: @Sendable () async -> String?
    let requiresToken: Bool
    let consentVersion: Int
    let app: AppInfo
    let userAgent: String
    let transport: any HTTPTransport
    let environment: FulmoEnvironment
  }

  var configuration: Configuration?
  var debugAssertions = true
  var pending: [QueuedEvent] = []
  var sealed: SealedBatch?
  var installID: String?
  var sessionID: String?
  var hasConsent = false
  var currentPath = "/"
  var backgroundedAt: Int64?
  var hasBeenBackgrounded = false
  var deferred: [DeferredCall] = []
  var flushTask: Task<Void, Never>?
  var backoffAttempt = 0
  var nextAttemptAt: Int64 = 0
  var pausedUntil: Int64 = 0
  var timerTask: Task<Void, Never>?
  var lifecycleObservers: [any NSObjectProtocol] = []

  /// Creates an instance; most apps use ``shared``.
  public init() {}

  // MARK: - Public API

  /// Configures the SDK once, at launch.
  ///
  /// `endpoint` is the full URL of the host backend's route, e.g. `https://example.com/fulmo/app`.
  /// `tokenProvider` is asked before every attempt and its token is never stored. With
  /// `requiresToken` false a `nil` token still sends, without `Authorization`.
  /// `debugAssertions` raises `assertionFailure` on invalid paths and event names in debug builds.
  public func configure(
    endpoint: URL,
    appName: String,
    tokenProvider: @escaping @Sendable () async -> String?,
    requiresToken: Bool = true,
    consentVersion: Int = 3,
    debugAssertions: Bool = true
  ) async {
    await configure(
      endpoint: endpoint,
      appName: appName,
      tokenProvider: tokenProvider,
      requiresToken: requiresToken,
      consentVersion: consentVersion,
      environment: .live(debugAssertions: debugAssertions)
    )
  }

  /// Records a screen. `path` is a screen template such as `/rides/detail` (contract section 4).
  public func screen(path: String, title: String? = nil) {
    guard let configuration else {
      deferUntilConfigured(.screen(path: path, title: title))
      return
    }
    if let violation = PathValidator.violation(for: path) {
      reportMisuse("invalid screen path, \(violation.rawValue)", detail: path)
      return
    }
    currentPath = path
    let identified = hasConsent
    enqueue(
      WireEvent(
        type: .pageView,
        ts: configuration.environment.clock.nowMilliseconds(),
        path: path,
        title: InputRules.title(title),
        sid: identified ? sessionID : nil,
        tid: identified ? installID : nil
      ))
  }

  /// Records a custom event on the current screen. Skipped without an analytics grant, because the
  /// backend discards tier 0 custom events (contract section 5).
  public func event(_ name: String, props: [String: FulmoValue] = [:]) {
    guard let configuration else {
      deferUntilConfigured(.event(name: name, props: props))
      return
    }
    guard InputRules.isValidEventName(name) else {
      reportMisuse("invalid event name", detail: name)
      return
    }
    guard !InputRules.reservedEventNames.contains(name) else {
      reportMisuse("reserved event name", detail: name)
      return
    }
    guard hasConsent else {
      fulmoLog.debug("custom event skipped without an analytics grant")
      return
    }
    let cleaned = InputRules.props(props)
    enqueue(
      WireEvent(
        type: .event,
        ts: configuration.environment.clock.nowMilliseconds(),
        path: currentPath,
        evt: EventPayload(name: name, props: cleaned.isEmpty ? nil : cleaned),
        sid: sessionID,
        tid: installID
      ))
  }

  /// Applies the user's in-app analytics choice. Call it at launch with the stored choice, and
  /// whenever the user changes it.
  public func setConsent(analytics granted: Bool) {
    guard let configuration else {
      deferUntilConfigured(.consent(granted: granted))
      return
    }
    let store = configuration.environment.secureStore
    if granted {
      guard !hasConsent else { return }
      let tid =
        store.readInstallID() ?? Identifiers.installID(using: configuration.environment.random)
      do {
        try store.writeInstallID(tid)
      } catch {
        fulmoLog.error("keychain write failed; install id kept in memory only")
      }
      installID = tid
      hasConsent = true
      startSession(cold: !hasBeenBackgrounded)
    } else {
      store.deleteInstallID()
      installID = nil
      sessionID = nil
      hasConsent = false
      purgeIdentifiedEvents()
      persist()
    }
  }

  /// Whether analytics is currently granted.
  public var analyticsConsent: Bool { hasConsent }

  /// Sends queued events now, unless a backoff or a 404 pause is running.
  public func flush() async {
    await flush(trigger: .manual)
  }

  /// Call when the app moves to the background: flushes and starts the 30 minute session clock.
  public func appDidEnterBackground() async {
    guard let configuration else { return }
    backgroundedAt = configuration.environment.clock.nowMilliseconds()
    hasBeenBackgrounded = true
    stopTimer()
    #if canImport(UIKit)
      if configuration.environment.usesBackgroundTask { await BackgroundFlushTask.begin() }
    #endif
    await flush(trigger: .background)
    #if canImport(UIKit)
      if configuration.environment.usesBackgroundTask { await BackgroundFlushTask.end() }
    #endif
  }

  /// Call when the app returns to the foreground: a new session after 30 minutes away.
  public func appWillEnterForeground() {
    guard let configuration else { return }
    let now = configuration.environment.clock.nowMilliseconds()
    if hasConsent, let backgroundedAt, now - backgroundedAt > Limits.sessionTimeoutMs {
      startSession(cold: false)
    }
    backgroundedAt = nil
    startTimer()
  }

  /// Opt-in: observes UIApplication background and foreground notifications on iOS.
  public func startObservingLifecycle() {
    #if canImport(UIKit)
      guard lifecycleObservers.isEmpty else { return }
      let center = NotificationCenter.default
      lifecycleObservers.append(
        center.addObserver(
          forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
          guard let self else { return }
          Task { await self.appDidEnterBackground() }
        })
      lifecycleObservers.append(
        center.addObserver(
          forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
          guard let self else { return }
          Task { await self.appWillEnterForeground() }
        })
    #endif
  }

  /// Removes the observers added by ``startObservingLifecycle()``.
  public func stopObservingLifecycle() {
    for observer in lifecycleObservers {
      NotificationCenter.default.removeObserver(observer)
    }
    lifecycleObservers.removeAll()
  }

  // MARK: - Configuration

  func configure(
    endpoint: URL,
    appName: String,
    tokenProvider: @escaping @Sendable () async -> String?,
    requiresToken: Bool,
    consentVersion: Int,
    environment: FulmoEnvironment
  ) async {
    guard configuration == nil else {
      fulmoLog.notice("configure called twice; ignored")
      return
    }
    let device: DeviceSnapshot
    // Calls arriving during this suspension are deferred and replayed below.
    if let injected = environment.device {
      device = injected
    } else if let provider = environment.deviceProvider {
      device = await provider()
    } else {
      device = await DeviceSnapshot.current()
    }
    guard configuration == nil else { return }
    debugAssertions = environment.debugAssertions
    let name = InputRules.appName(appName)
    if name != appName {
      reportMisuse("app name must match [A-Za-z0-9._-]{1,64}", detail: appName)
    }
    let userAgent = device.userAgent(appName: name)
    configuration = Configuration(
      endpoint: endpoint,
      appName: name,
      tokenProvider: tokenProvider,
      requiresToken: requiresToken,
      consentVersion: max(1, consentVersion),
      app: device.appInfo(name: name),
      userAgent: userAgent,
      transport: environment.transport ?? URLSessionTransport(userAgent: userAgent),
      environment: environment
    )
    restoreState(environment)
    if hasConsent {
      startSession(cold: true)
    }
    persist()
    startTimer()
    replayDeferred()
  }

  /// Holds a call made before configuration finished. At the cap a screen or event is dropped,
  /// while a consent choice displaces the newest screen or event (or the newest earlier choice).
  private func deferUntilConfigured(_ call: DeferredCall) {
    if deferred.count >= Limits.preConfigureBuffer {
      guard call.isConsent else {
        fulmoLog.error("call before configure dropped; pre-configure buffer full")
        return
      }
      deferred.remove(at: deferred.lastIndex { !$0.isConsent } ?? deferred.count - 1)
    }
    deferred.append(call)
  }

  /// Replays deferred calls in order; consent rules apply as each one is processed.
  private func replayDeferred() {
    let calls = deferred
    deferred.removeAll()
    for call in calls {
      switch call {
      case .screen(let path, let title):
        screen(path: path, title: title)
      case .event(let name, let props):
        event(name, props: props)
      case .consent(let granted):
        setConsent(analytics: granted)
      }
    }
  }

  private func restoreState(_ environment: FulmoEnvironment) {
    var freshInstall = false
    do {
      if let snapshot = try environment.queueStore.load() {
        pending = snapshot.pending
        sealed = snapshot.sealed
      } else {
        freshInstall = true
      }
    } catch {
      fulmoLog.error("queue file unreadable; starting empty")
    }
    // Keychain items survive an uninstall; a missing queue file means a new install.
    if freshInstall {
      environment.secureStore.deleteInstallID()
    }
    installID = environment.secureStore.readInstallID()
    hasConsent = installID != nil
    if !hasConsent {
      purgeIdentifiedEvents()
    }
    pruneExpired()
  }

  // MARK: - Queue

  private func now() -> Int64 {
    configuration?.environment.clock.nowMilliseconds() ?? 0
  }

  private func startSession(cold: Bool) {
    guard let configuration else { return }
    sessionID = Identifiers.uuidV4(using: configuration.environment.random)
    enqueue(
      WireEvent(
        type: .event,
        ts: configuration.environment.clock.nowMilliseconds(),
        path: "/",
        evt: EventPayload(name: InputRules.appOpen, props: ["cold": .bool(cold)]),
        sid: sessionID,
        tid: installID
      ))
  }

  private func enqueue(_ event: WireEvent) {
    guard let configuration else { return }
    let claim: ConsentClaim? =
      event.isIdentified ? .granted(version: configuration.consentVersion) : nil
    pending.append(QueuedEvent(event: event, consent: claim))
    pruneExpired()
    let capacity = max(0, Limits.queueCap - (sealed?.events.count ?? 0))
    if pending.count > capacity {
      pending.removeFirst(pending.count - capacity)
    }
    persist()
    if configuration.environment.autoFlush, pending.count >= Limits.flushThreshold,
      flushTask == nil
    {
      Task { [weak self] in await self?.flush(trigger: .threshold) }
    }
  }

  @discardableResult
  private func pruneExpired() -> Bool {
    let cutoff = now() - Limits.maxEventAgeMs
    let before = pending.count
    pending.removeAll { $0.event.ts < cutoff }
    var changed = pending.count != before
    if let batch = sealed, batch.events.allSatisfy({ $0.ts < cutoff }) {
      sealed = nil
      changed = true
    }
    return changed
  }

  private func purgeIdentifiedEvents() {
    pending.removeAll { $0.event.isIdentified || $0.consent?.a == 1 }
    if let batch = sealed, batch.consent?.a == 1 || batch.events.contains(where: \.isIdentified) {
      sealed = nil
    }
  }

  private func persist() {
    guard let configuration else { return }
    do {
      try configuration.environment.queueStore.save(
        QueueSnapshot(pending: pending, sealed: sealed))
    } catch {
      fulmoLog.error("queue write failed: \(error.localizedDescription, privacy: .public)")
    }
  }

  /// The oldest up to 50 pending events with the same consent claim, sealed once.
  private func sealNextBatch() -> SealedBatch? {
    if let sealed { return sealed }
    guard let configuration, let first = pending.first else { return nil }
    var events: [WireEvent] = []
    for item in pending {
      guard item.consent == first.consent, events.count < Limits.batchSize else { break }
      events.append(item.event)
    }
    pending.removeFirst(events.count)
    let batch = SealedBatch(
      id: Identifiers.uuidV4(using: configuration.environment.random),
      consent: first.consent,
      events: events
    )
    sealed = batch
    persist()
    return batch
  }

  private func discardSealed(_ id: String) {
    guard sealed?.id == id else { return }
    sealed = nil
    persist()
  }

  // MARK: - Flush

  private func startTimer() {
    guard let configuration, configuration.environment.autoFlush, timerTask == nil else { return }
    timerTask = Task { [weak self] in
      while !Task.isCancelled {
        do {
          try await Task.sleep(for: Limits.flushInterval)
        } catch {
          return
        }
        await self?.flush(trigger: .timer)
      }
    }
  }

  private func stopTimer() {
    timerTask?.cancel()
    timerTask = nil
  }

  /// Runs one flush at a time. Other triggers return while one is running; the background
  /// trigger waits for it and then drains, so the background task outlives the in-flight send.
  func flush(trigger: FlushTrigger) async {
    while let running = flushTask {
      guard trigger == .background else { return }
      await running.value
    }
    guard let configuration else { return }
    // The task inherits this actor's isolation, so it starts only once `flushTask` is set.
    let task = Task {
      await self.drain(trigger: trigger, configuration: configuration)
      self.flushTask = nil
    }
    flushTask = task
    await task.value
  }

  private func drain(trigger: FlushTrigger, configuration: Configuration) async {
    for _ in 0..<Limits.maxBatchesPerFlush {
      if pruneExpired() { persist() }
      let current = now()
      guard current >= pausedUntil else { return }
      guard current >= nextAttemptAt || trigger == .background else { return }
      guard sealed != nil || !pending.isEmpty else { return }
      let token = await configuration.tokenProvider()
      if configuration.requiresToken, token == nil { return }
      guard let batch = sealNextBatch() else { return }
      let outcome = await deliver(batch, token: token, configuration: configuration)
      if outcome == .kept { return }
    }
  }

  private func deliver(
    _ batch: SealedBatch, token initialToken: String?, configuration: Configuration
  ) async -> DeliveryOutcome {
    var token = initialToken
    var retriedUnauthorized = false
    while true {
      let request: URLRequest
      do {
        request = try makeRequest(for: batch, token: token, configuration: configuration)
      } catch {
        fulmoLog.error("batch could not be encoded; dropped")
        discardSealed(batch.id)
        return .dropped
      }
      let response: HTTPResponse
      do {
        response = try await configuration.transport.send(request)
      } catch {
        scheduleBackoff(retryAfter: nil)
        return .kept
      }
      // Consent may have been withdrawn while the request was in flight.
      guard sealed?.id == batch.id else { return .dropped }
      switch response.status {
      case 200..<300:
        discardSealed(batch.id)
        backoffAttempt = 0
        nextAttemptAt = 0
        logAccepted(response, batchID: batch.id)
        return .delivered
      case 401, 403:
        // One immediate retry when the provider hands out a different token; otherwise keep the
        // batch and back off like a transient failure, so an expired token cannot spin.
        if !retriedUnauthorized {
          retriedUnauthorized = true
          let fresh = await configuration.tokenProvider()
          guard sealed?.id == batch.id else { return .dropped }
          if let fresh, fresh != token {
            token = fresh
            continue
          }
        }
        scheduleBackoff(retryAfter: nil)
        fulmoLog.notice(
          "batch \(batch.id, privacy: .public) unauthorized (\(response.status, privacy: .public)); backing off"
        )
        return .kept
      case 404:
        discardSealed(batch.id)
        pausedUntil = now() + Limits.notFoundPauseMs
        fulmoLog.notice("app ingest is off on the backend; pausing for 1 hour")
        return .dropped
      case 429:
        scheduleBackoff(retryAfter: retryAfterSeconds(response))
        return .kept
      case 500..<600:
        scheduleBackoff(retryAfter: nil)
        return .kept
      case 400..<500:
        discardSealed(batch.id)
        fulmoLog.error(
          "batch \(batch.id, privacy: .public) dropped with status \(response.status, privacy: .public)"
        )
        return .dropped
      default:
        scheduleBackoff(retryAfter: nil)
        return .kept
      }
    }
  }

  func makeRequest(
    for batch: SealedBatch, token: String?, configuration: Configuration
  ) throws -> URLRequest {
    let body = BatchBody(
      sentAt: configuration.environment.clock.nowMilliseconds(),
      app: configuration.app,
      consent: batch.consent,
      events: batch.events
    )
    let json = try body.encoded()
    var request = URLRequest(
      url: configuration.endpoint,
      cachePolicy: .reloadIgnoringLocalCacheData,
      timeoutInterval: Limits.requestTimeout
    )
    request.httpMethod = "POST"
    request.httpShouldHandleCookies = false
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue(configuration.userAgent, forHTTPHeaderField: "User-Agent")
    request.setValue(batch.id, forHTTPHeaderField: "X-Fulmo-Batch-Id")
    if let token {
      request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }
    if json.count > Limits.gzipThreshold, let compressed = Gzip.compress(json) {
      request.setValue("gzip", forHTTPHeaderField: "Content-Encoding")
      request.httpBody = compressed
    } else {
      request.httpBody = json
    }
    return request
  }

  private func scheduleBackoff(retryAfter: Double?) {
    guard let configuration else { return }
    let random = configuration.environment.random.unitInterval()
    let delaySeconds: Double
    if let retryAfter {
      delaySeconds = retryAfter * (1 + random * Limits.retryAfterJitter)
    } else {
      let ceiling = min(
        Limits.backoffCapSeconds, Limits.backoffBaseSeconds * pow(2, Double(backoffAttempt)))
      delaySeconds = random * ceiling
    }
    backoffAttempt = min(backoffAttempt + 1, 30)
    nextAttemptAt = now() + Int64(delaySeconds * 1000)
  }

  private func retryAfterSeconds(_ response: HTTPResponse) -> Double? {
    guard let raw = response.headers["retry-after"],
      let seconds = Double(raw.trimmingCharacters(in: .whitespaces)), seconds >= 0, seconds.isFinite
    else { return nil }
    return seconds
  }

  private func logAccepted(_ response: HTTPResponse, batchID: String) {
    #if DEBUG
      guard !response.body.isEmpty else { return }
      do {
        let summary = try JSONDecoder().decode(AcceptedSummary.self, from: response.body)
        for rejection in summary.rejected ?? [] {
          fulmoLog.debug(
            "batch \(batchID, privacy: .public) event \(rejection.i, privacy: .public) rejected: \(rejection.reason, privacy: .public)"
          )
        }
      } catch {
        fulmoLog.debug("batch \(batchID, privacy: .public) accepted without a summary")
      }
    #endif
  }

  private func reportMisuse(_ message: String, detail: String) {
    fulmoLog.error("\(message, privacy: .public): \(detail, privacy: .private)")
    if debugAssertions {
      assertionFailure("FulmoAnalytics: \(message)")
    }
  }
}
