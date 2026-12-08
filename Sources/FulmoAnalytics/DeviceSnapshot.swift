import Foundation

#if canImport(UIKit)
  import UIKit
#endif

/// The device class in the User-Agent comment.
enum DeviceClass: String, Sendable {
  case iPhone
  case iPad
  case mac = "Mac"
}

/// App and OS facts read once at configure time.
struct DeviceSnapshot: Sendable, Equatable {
  var version: String
  var build: String
  var osName: String
  var osVersion: String
  var deviceClass: DeviceClass
  var lang: String?
  var tz: String?

  var os: String { "\(osName) \(osVersion)" }

  /// Contract 2.2 knows only `mobile` and `tablet`; a Mac counts as a tablet.
  var deviceKind: String { deviceClass == .iPhone ? "mobile" : "tablet" }

  func appInfo(name: String) -> AppInfo {
    AppInfo(
      name: name, version: version, build: build, os: os, device: deviceKind, lang: lang, tz: tz)
  }

  /// `{AppName}/{version} ({os}; {iPhone|iPad|Mac})`, ASCII, at most 128 characters.
  func userAgent(appName: String) -> String {
    let value = "\(appName)/\(version) (\(osName) \(osVersion); \(deviceClass.rawValue))"
    return String(value.filter(\.isASCII).prefix(128))
  }

  @MainActor
  static func current(bundle: Bundle = .main) -> DeviceSnapshot {
    let info = bundle.infoDictionary ?? [:]
    let version = InputRules.version(info["CFBundleShortVersionString"] as? String)
    let build = InputRules.build(info["CFBundleVersion"] as? String)
    let osVersion = ProcessInfo.processInfo.operatingSystemVersion
    var versionString = "\(osVersion.majorVersion).\(osVersion.minorVersion)"
    if osVersion.patchVersion > 0 {
      versionString += ".\(osVersion.patchVersion)"
    }
    #if canImport(UIKit)
      let isPad = UIDevice.current.userInterfaceIdiom == .pad
      let osName = isPad ? "iPadOS" : "iOS"
      let deviceClass: DeviceClass = isPad ? .iPad : .iPhone
    #else
      // The contract has no macOS value; macOS builds report as iPadOS on a Mac.
      let osName = "iPadOS"
      let deviceClass = DeviceClass.mac
    #endif
    return DeviceSnapshot(
      version: version,
      build: build,
      osName: osName,
      osVersion: versionString,
      deviceClass: deviceClass,
      lang: currentLanguage(),
      tz: currentTimeZone()
    )
  }

  static func currentLanguage() -> String? {
    guard let code = Locale.current.language.languageCode?.identifier.lowercased() else {
      return nil
    }
    var tag = code
    if let region = Locale.current.region?.identifier, InputRules.matches(region, #"\A[A-Z]{2}\z"#)
    {
      tag += "-\(region)"
    }
    return InputRules.matches(tag, #"\A[a-z]{2,3}(-[A-Z]{2})?\z"#) ? tag : nil
  }

  static func currentTimeZone() -> String? {
    let identifier = TimeZone.current.identifier
    let pattern = #"\A[A-Za-z_+-]{1,32}(/[A-Za-z0-9_+-]{1,32}){0,2}\z"#
    return InputRules.matches(identifier, pattern) ? identifier : nil
  }
}
