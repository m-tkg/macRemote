import Combine
import Foundation
import MacRemoteCore

enum DeviceRole: String, CaseIterable, Identifiable {
  case main
  case secondary

  var id: String { rawValue }

  var title: String {
    switch self {
    case .main: "Main"
    case .secondary: "Secondary"
    }
  }
}

struct SessionSettings: Equatable {
  var role: DeviceRole
  var interfaceName: String
  var compression: TileCompression
  var maximumInFlight: Int
  var clipboardSharingEnabled: Bool
}

final class AppSettings: ObservableObject {
  private let defaults: UserDefaults

  @Published var role: DeviceRole {
    didSet { defaults.set(role.rawValue, forKey: "role") }
  }

  @Published var interfaceName: String {
    didSet { defaults.set(interfaceName, forKey: "interfaceName") }
  }

  @Published var compression: TileCompression {
    didSet { defaults.set(compression.rawValue, forKey: "compression") }
  }

  @Published var maximumInFlight: Int {
    didSet { defaults.set(maximumInFlight, forKey: "maximumInFlight") }
  }

  @Published var clipboardSharingEnabled: Bool {
    didSet { defaults.set(clipboardSharingEnabled, forKey: "clipboardSharingEnabled") }
  }

  var snapshot: SessionSettings {
    SessionSettings(
      role: role,
      interfaceName: normalizedInterfaceName,
      compression: compression,
      maximumInFlight: min(3, max(1, maximumInFlight)),
      clipboardSharingEnabled: clipboardSharingEnabled)
  }

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    role = DeviceRole(rawValue: defaults.string(forKey: "role") ?? "main") ?? .main
    let savedInterfaceName = defaults.string(forKey: "interfaceName")
    if !defaults.bool(forKey: "didMigrateBridge0ToAuto") {
      let migratedInterfaceName = savedInterfaceName == "bridge0"
        ? NetworkInterfaceSelection.automaticName : (savedInterfaceName ?? "auto")
      interfaceName = migratedInterfaceName
      defaults.set(migratedInterfaceName, forKey: "interfaceName")
      defaults.set(true, forKey: "didMigrateBridge0ToAuto")
    } else {
      interfaceName = savedInterfaceName ?? "auto"
    }
    let rawCompression = defaults.integer(forKey: "compression")
    let compressionValue = UInt8(exactly: rawCompression) ?? TileCompression.none.rawValue
    compression = TileCompression(rawValue: compressionValue) ?? .none
    let savedMaximum = defaults.object(forKey: "maximumInFlight") as? Int ?? 3
    maximumInFlight = min(3, max(1, savedMaximum))
    clipboardSharingEnabled = defaults.object(forKey: "clipboardSharingEnabled") as? Bool ?? true
  }

  private var normalizedInterfaceName: String {
    let trimmed = interfaceName.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.lowercased() == NetworkInterfaceSelection.automaticName ? "auto" : trimmed
  }
}
