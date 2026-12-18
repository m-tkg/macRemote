import AudioToolbox
import CoreAudio
import Foundation
import OSLog

/// The output control that Secondary changes while it streams audio.
enum AudioOutputControl: String, Codable {
  /// `kAudioDevicePropertyMute`; values are 0 (unmuted) or 1 (muted).
  case mute
  /// Output volume scalar in 0...1.
  case volume
}

/// One device's controls that macRemote changed and must put back.
///
/// Each element (the main element or one channel) is recorded on its own so that a device with
/// per-channel controls keeps its balance, and so that an element the user changes by hand is
/// left alone while the others are still restored.
struct PendingAudioRestore: Codable, Equatable {
  struct Element: Codable, Equatable {
    let element: UInt32
    let original: Float
    let applied: Float
  }

  let deviceUID: String
  let control: AudioOutputControl
  var elements: [Element]
}

/// CoreAudio access used by `SystemAudioMuteController`. Calls arrive on one serial queue.
protocol SystemAudioDeviceBackend: AnyObject {
  func defaultOutputDeviceUID() -> String?
  /// Current values of the writable elements of `control`, keyed by element.
  /// Returns nil when the device is not present, and an empty dictionary when it is present
  /// but has no writable element for `control`.
  func controlValues(_ control: AudioOutputControl, deviceUID: String) -> [UInt32: Float]?
  func setControlValue(
    _ value: Float, control: AudioOutputControl, element: UInt32, deviceUID: String) -> Bool
  /// Reports changes of the default output device and of the device list until stopped.
  func startSystemObserving(_ onChange: @escaping () -> Void)
  func stopSystemObserving()
  /// Reports changes of one device's mute and volume controls until stopped.
  func startDeviceObserving(deviceUID: String, onChange: @escaping () -> Void)
  func stopDeviceObserving()
}

final class NoopAudioDeviceBackend: SystemAudioDeviceBackend {
  func defaultOutputDeviceUID() -> String? { nil }
  func controlValues(_ control: AudioOutputControl, deviceUID: String) -> [UInt32: Float]? { nil }
  func setControlValue(
    _ value: Float, control: AudioOutputControl, element: UInt32, deviceUID: String
  ) -> Bool { false }
  func startSystemObserving(_ onChange: @escaping () -> Void) {}
  func stopSystemObserving() {}
  func startDeviceObserving(deviceUID: String, onChange: @escaping () -> Void) {}
  func stopDeviceObserving() {}
}

final class CoreAudioDeviceBackend: SystemAudioDeviceBackend {
  private let listenerQueue = DispatchQueue(label: "com.mtkg.macRemote.coreaudio-listener")
  private var systemListener: AudioObjectPropertyListenerBlock?
  private var deviceListener: AudioObjectPropertyListenerBlock?
  private var observedDeviceID = AudioObjectID(kAudioObjectUnknown)
  private var observedAddresses: [AudioObjectPropertyAddress] = []

  private static let systemAddresses = [
    AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDefaultOutputDevice,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain),
    AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDevices,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain),
  ]

  deinit {
    stopDeviceObserving()
    stopSystemObserving()
  }

  func defaultOutputDeviceUID() -> String? {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDefaultOutputDevice,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain)
    var deviceID = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    let status = AudioObjectGetPropertyData(
      AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID)
    guard status == noErr, deviceID != AudioObjectID(kAudioObjectUnknown) else { return nil }
    return deviceUID(for: deviceID)
  }

  func controlValues(_ control: AudioOutputControl, deviceUID: String) -> [UInt32: Float]? {
    guard let deviceID = deviceID(for: deviceUID) else { return nil }
    let selector = Self.selector(for: control)
    var values: [UInt32: Float] = [:]
    for element in writableElements(selector, deviceID: deviceID) {
      var address = AudioObjectPropertyAddress(
        mSelector: selector, mScope: kAudioObjectPropertyScopeOutput, mElement: element)
      switch control {
      case .mute:
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value) == noErr
        else { return nil }
        values[element] = value == 0 ? 0 : 1
      case .volume:
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value) == noErr
        else { return nil }
        values[element] = min(1, max(0, Float(value)))
      }
    }
    return values
  }

  func setControlValue(
    _ value: Float, control: AudioOutputControl, element: UInt32, deviceUID: String
  ) -> Bool {
    guard let deviceID = deviceID(for: deviceUID) else { return false }
    var address = AudioObjectPropertyAddress(
      mSelector: Self.selector(for: control), mScope: kAudioObjectPropertyScopeOutput,
      mElement: element)
    switch control {
    case .mute:
      var raw: UInt32 = value >= 0.5 ? 1 : 0
      return AudioObjectSetPropertyData(
        deviceID, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &raw) == noErr
    case .volume:
      var raw = Float32(min(1, max(0, value)))
      return AudioObjectSetPropertyData(
        deviceID, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), &raw) == noErr
    }
  }

  func startSystemObserving(_ onChange: @escaping () -> Void) {
    stopSystemObserving()
    let block: AudioObjectPropertyListenerBlock = { _, _ in onChange() }
    for var address in Self.systemAddresses {
      AudioObjectAddPropertyListenerBlock(
        AudioObjectID(kAudioObjectSystemObject), &address, listenerQueue, block)
    }
    systemListener = block
  }

  func stopSystemObserving() {
    guard let block = systemListener else { return }
    for var address in Self.systemAddresses {
      AudioObjectRemovePropertyListenerBlock(
        AudioObjectID(kAudioObjectSystemObject), &address, listenerQueue, block)
    }
    systemListener = nil
  }

  func startDeviceObserving(deviceUID: String, onChange: @escaping () -> Void) {
    stopDeviceObserving()
    guard let deviceID = deviceID(for: deviceUID) else { return }
    let block: AudioObjectPropertyListenerBlock = { _, _ in onChange() }
    var registered: [AudioObjectPropertyAddress] = []
    for control in [AudioOutputControl.mute, .volume] {
      let selector = Self.selector(for: control)
      for element in writableElements(selector, deviceID: deviceID) {
        var address = AudioObjectPropertyAddress(
          mSelector: selector, mScope: kAudioObjectPropertyScopeOutput, mElement: element)
        if AudioObjectAddPropertyListenerBlock(deviceID, &address, listenerQueue, block) == noErr {
          registered.append(address)
        }
      }
    }
    observedDeviceID = deviceID
    observedAddresses = registered
    deviceListener = block
  }

  func stopDeviceObserving() {
    if let block = deviceListener {
      for var address in observedAddresses {
        AudioObjectRemovePropertyListenerBlock(observedDeviceID, &address, listenerQueue, block)
      }
    }
    deviceListener = nil
    observedAddresses = []
    observedDeviceID = AudioObjectID(kAudioObjectUnknown)
  }

  private static func selector(for control: AudioOutputControl) -> AudioObjectPropertySelector {
    switch control {
    case .mute: return kAudioDevicePropertyMute
    case .volume: return kAudioDevicePropertyVolumeScalar
    }
  }

  private func deviceUID(for deviceID: AudioObjectID) -> String? {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyDeviceUID,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain)
    var unmanagedUID: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    let status = withUnsafeMutablePointer(to: &unmanagedUID) { pointer in
      AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, pointer)
    }
    guard status == noErr, let uid = unmanagedUID?.takeRetainedValue() else { return nil }
    return uid as String
  }

  private func deviceID(for targetUID: String) -> AudioObjectID? {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDevices,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(
      AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr,
      size > 0
    else { return nil }
    var devices = [AudioObjectID](
      repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(
      AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &devices) == noErr
    else { return nil }
    return devices.first { deviceUID(for: $0) == targetUID }
  }

  private func isWritable(_ deviceID: AudioObjectID, _ address: AudioObjectPropertyAddress) -> Bool {
    var address = address
    guard AudioObjectHasProperty(deviceID, &address) else { return false }
    var settable: DarwinBoolean = false
    guard AudioObjectIsPropertySettable(deviceID, &address, &settable) == noErr else {
      return false
    }
    return settable.boolValue
  }

  /// The main element when it is writable, otherwise every writable output channel.
  private func writableElements(
    _ selector: AudioObjectPropertySelector, deviceID: AudioObjectID
  ) -> [UInt32] {
    let main = AudioObjectPropertyAddress(
      mSelector: selector, mScope: kAudioObjectPropertyScopeOutput,
      mElement: kAudioObjectPropertyElementMain)
    if isWritable(deviceID, main) { return [kAudioObjectPropertyElementMain] }
    return (1...UInt32(max(1, outputChannelCount(deviceID)))).filter { element in
      isWritable(
        deviceID,
        AudioObjectPropertyAddress(
          mSelector: selector, mScope: kAudioObjectPropertyScopeOutput, mElement: element))
    }
  }

  private func outputChannelCount(_ deviceID: AudioObjectID) -> Int {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyStreamConfiguration,
      mScope: kAudioObjectPropertyScopeOutput,
      mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr, size > 0
    else { return 2 }
    let raw = UnsafeMutableRawPointer.allocate(
      byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
    defer { raw.deallocate() }
    guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, raw) == noErr else {
      return 2
    }
    let list = UnsafeMutableAudioBufferListPointer(
      raw.assumingMemoryBound(to: AudioBufferList.self))
    let channels = list.reduce(0) { $0 + Int($1.mNumberChannels) }
    return channels > 0 ? min(channels, 32) : 2
  }
}

/// Mutes Secondary's default output device while audio is streamed to Main, and puts it back.
///
/// All state and every backend call live on one serial queue. The public methods wait for the
/// queue, so they must not be called from it. What has to be restored is saved in UserDefaults
/// before a control is changed, and an entry is removed only after it has been restored or the
/// user has changed it by hand; entries for devices that are missing are retried when the device
/// list or the default output changes, at the next mute or unmute, and at the next launch.
final class SystemAudioMuteController {
  static let pendingRestoreDefaultsKey = "com.mtkg.macRemote.pendingAudioRestores"
  private static let tolerance: Float = 0.005

  private let backend: SystemAudioDeviceBackend
  private let defaults: UserDefaults
  private let queue = DispatchQueue(label: "com.mtkg.macRemote.audio-mute")
  private let logger = Logger(subsystem: "com.mtkg.macRemote", category: "audio")
  private var wantsMuted = false
  /// The entry this session applied to the current default output, if any.
  private var activeDeviceUID: String?
  private var deviceObservationGeneration: UInt64 = 0
  private var systemObservationStarted = false

  init(
    backend: SystemAudioDeviceBackend = CoreAudioDeviceBackend(),
    defaults: UserDefaults = .standard
  ) {
    self.backend = backend
    self.defaults = defaults
  }

  deinit {
    // No other reference exists, and the last one may be released on `queue` itself.
    backend.stopDeviceObserving()
    backend.stopSystemObserving()
  }

  /// Restores state left behind by an abnormal termination and starts watching for devices
  /// that come back, so that entries for missing devices are retried.
  func restorePendingOnLaunch() {
    queue.sync {
      startSystemObservingIfNeeded()
      retryPendingRestores()
    }
  }

  /// Mutes the default output device, or sets its volume to 0 if it cannot be muted.
  func beginMuting() {
    queue.sync {
      startSystemObservingIfNeeded()
      wantsMuted = true
      retryPendingRestores()
      applyToDefaultOutputIfNeeded()
    }
  }

  /// Restores what `beginMuting` changed, except controls the user has changed since.
  func endMuting() {
    queue.sync {
      wantsMuted = false
      stopDeviceObservation()
      activeDeviceUID = nil
      retryPendingRestores()
    }
  }

  /// Waits for work queued by CoreAudio notifications. Used by tests.
  func waitForPendingWork() {
    queue.sync {}
  }

  // MARK: - Queue-confined work

  private func startSystemObservingIfNeeded() {
    guard !systemObservationStarted else { return }
    systemObservationStarted = true
    backend.startSystemObserving { [weak self] in
      self?.queue.async { self?.handleSystemChange() }
    }
  }

  private func handleSystemChange() {
    if let active = activeDeviceUID, backend.defaultOutputDeviceUID() != active {
      stopDeviceObservation()
      activeDeviceUID = nil
    }
    retryPendingRestores()
    applyToDefaultOutputIfNeeded()
  }

  private func applyToDefaultOutputIfNeeded() {
    guard wantsMuted, activeDeviceUID == nil, let uid = backend.defaultOutputDeviceUID() else {
      return
    }
    // A leftover entry for this device means its state is not known to be the user's own.
    guard !loadPendingRestores().contains(where: { $0.deviceUID == uid }) else { return }
    // Watched even when nothing is changed, so a later switch to another device is handled
    // by the system observer and a hand change on this one is not overwritten.
    activeDeviceUID = uid

    let control: AudioOutputControl
    let target: Float
    let values: [UInt32: Float]
    if let muteValues = backend.controlValues(.mute, deviceUID: uid), !muteValues.isEmpty {
      control = .mute
      target = 1
      values = muteValues
    } else if let volumeValues = backend.controlValues(.volume, deviceUID: uid),
      !volumeValues.isEmpty
    {
      control = .volume
      target = 0
      values = volumeValues
    } else {
      return
    }

    let planned = values.keys.sorted().compactMap { element -> PendingAudioRestore.Element? in
      guard let original = values[element], abs(original - target) > Self.tolerance else {
        return nil
      }
      return PendingAudioRestore.Element(element: element, original: original, applied: target)
    }
    guard !planned.isEmpty else { return }

    // Saved first so that a crash between the write and the save cannot lose the original.
    var entry = PendingAudioRestore(deviceUID: uid, control: control, elements: planned)
    upsertPendingRestore(entry)
    entry.elements = planned.filter {
      backend.setControlValue(target, control: control, element: $0.element, deviceUID: uid)
    }
    if entry.elements.count != planned.count {
      logger.error("could not silence every output control")
    }
    if entry.elements.isEmpty {
      removePendingRestore(deviceUID: uid)
      return
    }
    upsertPendingRestore(entry)
    startDeviceObservation(deviceUID: uid)
  }

  private func startDeviceObservation(deviceUID: String) {
    deviceObservationGeneration &+= 1
    let generation = deviceObservationGeneration
    backend.startDeviceObserving(deviceUID: deviceUID) { [weak self] in
      self?.queue.async { self?.handleDeviceChange(generation: generation) }
    }
  }

  private func stopDeviceObservation() {
    deviceObservationGeneration &+= 1
    backend.stopDeviceObserving()
  }

  /// Drops every element the user has changed by hand, so it is never overwritten later.
  private func handleDeviceChange(generation: UInt64) {
    guard generation == deviceObservationGeneration, let uid = activeDeviceUID,
      var entry = loadPendingRestores().first(where: { $0.deviceUID == uid }),
      let values = backend.controlValues(entry.control, deviceUID: uid)
    else { return }
    let kept = entry.elements.filter { element in
      guard let current = values[element.element] else { return true }
      return abs(current - element.applied) <= Self.tolerance
    }
    guard kept.count != entry.elements.count else { return }
    entry.elements = kept
    if kept.isEmpty {
      removePendingRestore(deviceUID: uid)
    } else {
      upsertPendingRestore(entry)
    }
  }

  /// Restores every saved entry except the one this session is holding muted.
  private func retryPendingRestores() {
    var remaining: [PendingAudioRestore] = []
    for entry in loadPendingRestores() {
      if entry.deviceUID == activeDeviceUID {
        remaining.append(entry)
      } else if let left = restore(entry) {
        remaining.append(left)
      }
    }
    savePendingRestores(remaining)
  }

  /// Returns what is still left to restore, or nil when the entry is finished.
  private func restore(_ entry: PendingAudioRestore) -> PendingAudioRestore? {
    guard let values = backend.controlValues(entry.control, deviceUID: entry.deviceUID) else {
      return entry  // The device is not present; try again later.
    }
    var left = entry
    left.elements = entry.elements.filter { element in
      guard let current = values[element.element],
        abs(current - element.applied) <= Self.tolerance
      else {
        return false  // Changed by the user, or no longer controllable: leave it alone.
      }
      return !backend.setControlValue(
        element.original, control: entry.control, element: element.element,
        deviceUID: entry.deviceUID)
    }
    if !left.elements.isEmpty {
      logger.error("could not restore every output control; will retry")
    }
    return left.elements.isEmpty ? nil : left
  }

  private func loadPendingRestores() -> [PendingAudioRestore] {
    guard let data = defaults.data(forKey: Self.pendingRestoreDefaultsKey),
      let entries = try? JSONDecoder().decode([PendingAudioRestore].self, from: data)
    else { return [] }
    return entries
  }

  private func savePendingRestores(_ entries: [PendingAudioRestore]) {
    if entries.isEmpty {
      defaults.removeObject(forKey: Self.pendingRestoreDefaultsKey)
    } else if let data = try? JSONEncoder().encode(entries) {
      defaults.set(data, forKey: Self.pendingRestoreDefaultsKey)
    }
  }

  private func upsertPendingRestore(_ entry: PendingAudioRestore) {
    var entries = loadPendingRestores().filter { $0.deviceUID != entry.deviceUID }
    entries.append(entry)
    savePendingRestores(entries)
  }

  private func removePendingRestore(deviceUID: String) {
    savePendingRestores(loadPendingRestores().filter { $0.deviceUID != deviceUID })
  }
}
