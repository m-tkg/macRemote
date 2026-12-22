import Combine
import Foundation
import MacRemoteCore

/// The role this Mac takes in one session: Main when it connects out, Secondary when another
/// device connects to it.
enum DeviceRole: String, CaseIterable, Identifiable {
  case main
  case secondary

  var id: String { rawValue }
}

struct SessionSettings: Equatable {
  var interfaceName: String
  var compression: TileCompression
  var maximumInFlight: Int
  var clipboardSharingEnabled: Bool
  var audioSharingEnabled: Bool = true
  var hevcBitrateMbps: Int = 0
  /// Also listens on Wi-Fi and wired LAN for iPhone and iPad, and advertises over Bonjour.
  var mobileAccessEnabled: Bool = false
}

final class AppSettings: ObservableObject {
  private let defaults: UserDefaults

  @Published var interfaceName: String {
    didSet { defaults.set(interfaceName, forKey: "interfaceName") }
  }

  @Published var compression: TileCompression {
    didSet { defaults.set(compression.rawValue, forKey: "compression") }
  }

  @Published var maximumInFlight: Int {
    didSet { defaults.set(maximumInFlight, forKey: "maximumInFlight") }
  }

  @Published var hevcBitrateMbps: Int {
    didSet { defaults.set(hevcBitrateMbps, forKey: "hevcBitrateMbps") }
  }

  @Published var clipboardSharingEnabled: Bool {
    didSet { defaults.set(clipboardSharingEnabled, forKey: "clipboardSharingEnabled") }
  }

  @Published var audioSharingEnabled: Bool {
    didSet { defaults.set(audioSharingEnabled, forKey: "audioSharingEnabled") }
  }

  @Published var mobileAccessEnabled: Bool {
    didSet { defaults.set(mobileAccessEnabled, forKey: "mobileAccessEnabled") }
  }

  /// Key combinations shown as buttons over the remote screen.
  @Published var keyShortcuts: [KeyShortcut] {
    didSet { defaults.set(KeyShortcut.encodeList(keyShortcuts), forKey: "keyShortcuts") }
  }

  /// In full screen, keeps the display menu and shortcut buttons up instead of showing them
  /// only while the pointer is at the top-left corner.
  @Published var alwaysShowControlsInFullScreen: Bool {
    didSet { defaults.set(alwaysShowControlsInFullScreen, forKey: "alwaysShowControlsInFullScreen") }
  }

  @Published var showStatisticsOverlay: Bool {
    didSet { defaults.set(showStatisticsOverlay, forKey: "showStatisticsOverlay") }
  }

  var snapshot: SessionSettings {
    SessionSettings(
      interfaceName: normalizedInterfaceName,
      compression: compression,
      maximumInFlight: min(3, max(1, maximumInFlight)),
      clipboardSharingEnabled: clipboardSharingEnabled,
      audioSharingEnabled: audioSharingEnabled,
      hevcBitrateMbps: [0, 20, 50, 100].contains(hevcBitrateMbps) ? hevcBitrateMbps : 0,
      mobileAccessEnabled: mobileAccessEnabled)
  }

  func bind(to model: RemoteSessionModel, refreshInterfaceOptions: Bool) -> Set<AnyCancellable> {
    var subscriptions = Set<AnyCancellable>()
    subscriptions.insert($mobileAccessEnabled.dropFirst().sink { [weak self, weak model] enabled in
      guard let self, let model else { return }
      var updated = self.snapshot
      updated.mobileAccessEnabled = enabled
      model.restart(settings: updated)
    })
    subscriptions.insert($compression.dropFirst().sink { [weak self, weak model] compression in
      guard let self, let model else { return }
      model.updateCompression(compression, bitRateMbps: self.hevcBitrateMbps,
                              maximumInFlight: self.maximumInFlight)
    })
    subscriptions.insert($hevcBitrateMbps.dropFirst().sink { [weak self, weak model] bitRateMbps in
      guard let self, let model else { return }
      model.updateCompression(self.compression, bitRateMbps: bitRateMbps,
                              maximumInFlight: self.maximumInFlight)
    })
    subscriptions.insert($maximumInFlight.dropFirst().sink { [weak self, weak model] maximumInFlight in
      guard let self, let model else { return }
      model.updateCompression(self.compression, bitRateMbps: self.hevcBitrateMbps,
                              maximumInFlight: maximumInFlight)
    })
    subscriptions.insert($clipboardSharingEnabled.dropFirst().sink { [weak model] enabled in
      model?.setClipboardSharingEnabled(enabled)
    })
    subscriptions.insert($audioSharingEnabled.dropFirst().sink { [weak model] enabled in
      model?.setAudioSharingEnabled(enabled)
    })
    subscriptions.insert($showStatisticsOverlay.dropFirst().sink { [weak model] visible in
      model?.overlayVisible = visible
    })
    if refreshInterfaceOptions {
      subscriptions.insert(Timer.publish(every: 3, on: .main, in: .common).autoconnect()
        .sink { [weak model] _ in model?.refreshInterfaceOptions() })
    }
    return subscriptions
  }

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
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
    let rawCompression = defaults.object(forKey: "compression") as? Int
      ?? Int(TileCompression.automatic.rawValue)
    let compressionValue = UInt8(exactly: rawCompression) ?? TileCompression.automatic.rawValue
    compression = TileCompression(rawValue: compressionValue) ?? .automatic
    let savedMaximum = defaults.object(forKey: "maximumInFlight") as? Int ?? 3
    maximumInFlight = min(3, max(1, savedMaximum))
    let savedBitrate = defaults.object(forKey: "hevcBitrateMbps") as? Int ?? 0
    hevcBitrateMbps = [0, 20, 50, 100].contains(savedBitrate) ? savedBitrate : 0
    clipboardSharingEnabled = defaults.object(forKey: "clipboardSharingEnabled") as? Bool ?? true
    audioSharingEnabled = defaults.object(forKey: "audioSharingEnabled") as? Bool ?? true
    showStatisticsOverlay = defaults.object(forKey: "showStatisticsOverlay") as? Bool ?? false
    mobileAccessEnabled = defaults.object(forKey: "mobileAccessEnabled") as? Bool ?? false
    keyShortcuts = KeyShortcut.decodeList(defaults.data(forKey: "keyShortcuts"))
    alwaysShowControlsInFullScreen =
      defaults.object(forKey: "alwaysShowControlsInFullScreen") as? Bool ?? false
  }

  static let maximumKeyShortcuts = 10

  /// Adds the shortcut unless the same combination is already registered or the list is full.
  @discardableResult
  func addKeyShortcut(_ shortcut: KeyShortcut) -> Bool {
    guard keyShortcuts.count < Self.maximumKeyShortcuts,
      !keyShortcuts.contains(where: {
        $0.keyCode == shortcut.keyCode && $0.modifiers == shortcut.modifiers
      })
    else { return false }
    keyShortcuts.append(shortcut)
    return true
  }

  private var normalizedInterfaceName: String {
    let trimmed = interfaceName.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.lowercased() == NetworkInterfaceSelection.automaticName ? "auto" : trimmed
  }
}
