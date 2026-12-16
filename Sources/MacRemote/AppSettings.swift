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
}

final class AppSettings: ObservableObject {
  @Published var role: DeviceRole {
    didSet { UserDefaults.standard.set(role.rawValue, forKey: "role") }
  }

  @Published var interfaceName: String {
    didSet { UserDefaults.standard.set(interfaceName, forKey: "interfaceName") }
  }

  @Published var compression: TileCompression {
    didSet { UserDefaults.standard.set(compression.rawValue, forKey: "compression") }
  }

  @Published var maximumInFlight: Int {
    didSet { UserDefaults.standard.set(maximumInFlight, forKey: "maximumInFlight") }
  }

  var snapshot: SessionSettings {
    SessionSettings(
      role: role,
      interfaceName: interfaceName.trimmingCharacters(in: .whitespacesAndNewlines),
      compression: compression,
      maximumInFlight: min(3, max(1, maximumInFlight)))
  }

  init(defaults: UserDefaults = .standard) {
    role = DeviceRole(rawValue: defaults.string(forKey: "role") ?? "main") ?? .main
    interfaceName = defaults.string(forKey: "interfaceName") ?? "bridge0"
    let rawCompression = defaults.integer(forKey: "compression")
    let compressionValue = UInt8(exactly: rawCompression) ?? TileCompression.none.rawValue
    compression = TileCompression(rawValue: compressionValue) ?? .none
    let savedMaximum = defaults.object(forKey: "maximumInFlight") as? Int ?? 3
    maximumInFlight = min(3, max(1, savedMaximum))
  }
}
