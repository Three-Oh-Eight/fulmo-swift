#if canImport(UIKit)
  import UIKit

  /// Keeps the app alive while the background flush runs (`beginBackgroundTask`).
  @MainActor
  enum BackgroundFlushTask {
    private static var identifier: UIBackgroundTaskIdentifier = .invalid

    static func begin() {
      end()
      identifier = UIApplication.shared.beginBackgroundTask(withName: "FulmoAnalytics.flush") {
        MainActor.assumeIsolated { BackgroundFlushTask.end() }
      }
    }

    static func end() {
      guard identifier != .invalid else { return }
      UIApplication.shared.endBackgroundTask(identifier)
      identifier = .invalid
    }
  }
#endif
