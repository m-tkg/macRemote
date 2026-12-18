import AppKit
import CoreGraphics
import CryptoKit
import Foundation
import IOSurface
import MacRemoteCore
import MacRemoteVirtualDisplay
import OSLog
import ScreenCaptureKit
import SwiftUI

struct DiscoveredPeer: Identifiable, Equatable {
  let name: String
  let address: String
  let interfaceName: String
  let key: Data
  let ready: Bool
  let proto: UInt16
  var versionMatches: Bool { proto == protocolVersion }

  var id: String { "\(key.base64EncodedString())-\(interfaceName)-\(address)" }
}

private struct PeerObservation {
  let peer: DiscoveredPeer
  let lastSeen: TimeInterval
}

private final class DisplayResultBox {
  private let lock = NSLock()
  private var result: Result<SCDisplay, Error>?

  func store(_ result: Result<SCDisplay, Error>) {
    lock.lock()
    self.result = result
    lock.unlock()
  }

  func load() -> Result<SCDisplay, Error>? {
    lock.lock()
    defer { lock.unlock() }
    return result
  }
}

private struct QueuedInputEvent {
  let event: InputEvent
  let connectionID: ObjectIdentifier
  let generation: UInt64
}

private struct PeerRequestedDisconnect: LocalizedError {
  var errorDescription: String? { L10n.string("相手が接続を閉じました") }
}

private final class ConnectionHeartbeat {
  private let lock = NSLock()
  private var tracker = HeartbeatTracker(clock: { DispatchTime.now().uptimeNanoseconds })
  private var pingInFlight = false
  func start() {
    lock.lock()
    tracker.start()
    lock.unlock()
  }
  func received() {
    lock.lock()
    tracker.received()
    lock.unlock()
  }
  var timedOut: Bool {
    lock.lock()
    let result = tracker.isTimedOut()
    lock.unlock()
    return result
  }
  func beginPing() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard !pingInFlight else { return false }
    pingInFlight = true
    return true
  }
  func finishPing() {
    lock.lock()
    pingInFlight = false
    lock.unlock()
  }
}

private final class ResultBox<Value> {
  private let lock = NSLock()
  private var result: Result<Value, Error>?

  func store(_ result: Result<Value, Error>) {
    lock.lock()
    self.result = result
    lock.unlock()
  }

  func load() -> Result<Value, Error>? {
    lock.lock()
    defer { lock.unlock() }
    return result
  }
}

private final class SecondaryCaptureState {
  private let lock = NSLock()
  private var selectionState: DisplaySelectionState
  private var appliedSelection: DisplaySelection
  private var sender: ScreenCaptureSender
  private var compression: TileCompression = .none
  private var bitRateMbps = 50
  private var maximumInFlight = 3
  private var audioEnabled = true

  init(selection: DisplaySelection, sender: ScreenCaptureSender, compression: TileCompression,
       bitRateMbps: Int, maximumInFlight: Int, audioEnabled: Bool = true) {
    selectionState = DisplaySelectionState(selection: selection)
    appliedSelection = selection
    self.sender = sender
    self.compression = compression
    self.bitRateMbps = bitRateMbps
    self.maximumInFlight = maximumInFlight
    self.audioEnabled = audioEnabled
  }

  func request(_ selection: DisplaySelection, list: DisplayList) -> UInt64 {
    lock.lock()
    defer { lock.unlock() }
    _ = selectionState.choose(selection, from: list)
    return selectionState.revision
  }

  func snapshot() -> (DisplaySelection?, UInt64) {
    lock.lock()
    defer { lock.unlock() }
    return (selectionState.selection, selectionState.revision)
  }

  func accepts(_ revision: UInt64) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return selectionState.accepts(revision: revision)
  }

  func hasPendingSelection() -> Bool {
    lock.lock(); defer { lock.unlock() }
    return selectionState.selection != appliedSelection
  }

  func markApplied(_ selection: DisplaySelection) {
    lock.lock(); appliedSelection = selection; lock.unlock()
  }

  func senderSnapshot() -> ScreenCaptureSender {
    lock.lock()
    defer { lock.unlock() }
    return sender
  }

  func setCompression(_ value: TileCompression, bitRateMbps: Int, maximumInFlight: Int) {
    lock.lock()
    compression = value
    self.bitRateMbps = bitRateMbps
    self.maximumInFlight = maximumInFlight
    lock.unlock()
  }

  func compressionSnapshot() -> TileCompression {
    lock.lock()
    defer { lock.unlock() }
    return compression
  }

  func bitRateSnapshot() -> Int {
    lock.lock(); defer { lock.unlock() }; return bitRateMbps
  }

  func maximumInFlightSnapshot() -> Int {
    lock.lock(); defer { lock.unlock() }; return maximumInFlight
  }

  /// Records the latest audio request and applies it to the current sender. Holding the lock
  /// across both keeps a sender swap from installing a sender with an older value.
  func setAudioEnabled(_ value: Bool) {
    lock.lock(); defer { lock.unlock() }
    audioEnabled = value
    sender.setAudioEnabled(value)
  }

  func audioEnabledSnapshot() -> Bool {
    lock.lock(); defer { lock.unlock() }; return audioEnabled
  }

  func replaceSender(_ sender: ScreenCaptureSender) {
    lock.lock()
    self.sender = sender
    sender.setAudioEnabled(audioEnabled)
    lock.unlock()
  }

  func acknowledge(_ frame: UInt32) {
    senderSnapshot().acknowledge(frame)
  }
}

private final class DisplayReconfigurationMonitor {
  private static let callback: CGDisplayReconfigurationCallBack = { _, _, context in
    guard let context else { return }
    Unmanaged<DisplayReconfigurationMonitor>.fromOpaque(context)
      .takeUnretainedValue().scheduleUpdate()
  }

  private let lock = NSLock()
  private let connection: RecordConnection
  private let isActive: () -> Bool
  private let makeList: () -> DisplayList?
  private var lastList: DisplayList
  private var workItem: DispatchWorkItem?
  private var registered = false

  init(
    connection: RecordConnection, initialList: DisplayList,
    isActive: @escaping () -> Bool, makeList: @escaping () -> DisplayList?
  ) {
    self.connection = connection
    lastList = initialList
    self.isActive = isActive
    self.makeList = makeList
  }

  func start() {
    lock.lock()
    guard !registered else {
      lock.unlock()
      return
    }
    registered = true
    lock.unlock()
    let context = Unmanaged.passUnretained(self).toOpaque()
    CGDisplayRegisterReconfigurationCallback(Self.callback, context)
  }

  func stop() {
    lock.lock()
    let shouldUnregister = registered
    registered = false
    workItem?.cancel()
    workItem = nil
    lock.unlock()
    if shouldUnregister {
      CGDisplayRemoveReconfigurationCallback(
        Self.callback, Unmanaged.passUnretained(self).toOpaque())
    }
  }

  private func scheduleUpdate() {
    lock.lock()
    guard registered else {
      lock.unlock()
      return
    }
    workItem?.cancel()
    let item = DispatchWorkItem { [weak self] in self?.sendUpdate() }
    workItem = item
    lock.unlock()
    DispatchQueue.global(qos: .utility).asyncAfter(
      deadline: .now() + .milliseconds(250), execute: item)
  }

  private func sendUpdate() {
    guard isActive(), let list = makeList() else { return }
    lock.lock()
    guard registered, list != lastList else {
      lock.unlock()
      return
    }
    lastList = list
    workItem = nil
    lock.unlock()
    try? connection.send(.control, ControlMessage.displayList(list).encoded)
  }
}

protocol SessionTCPListener: AnyObject {
  func accept(timeout: TimeInterval) throws -> SocketTransport?
  func close()
}

extension TCPListener: SessionTCPListener {}

protocol SessionBeaconListener: AnyObject {
  func updateInterfaces(_ interfaces: [LinkInterface])
  func receiveNextWithInterface(timeout: TimeInterval) throws -> (Beacon, String, String)?
  func close()
}

extension BeaconListener: SessionBeaconListener {}

final class RemoteSessionModel: ObservableObject {
  @Published private(set) var settings = SessionSettings(
    role: .main, interfaceName: NetworkInterfaceSelection.automaticName,
    compression: .automatic, maximumInFlight: 3,
    clipboardSharingEnabled: true)
  @Published private(set) var peers: [DiscoveredPeer] = []
  @Published private(set) var interfaceOptions: [NetworkInterfaceOption] = []
  @Published private(set) var explorationSecondsRemaining: Int?
  @Published private(set) var explorationMessage: String?
  @Published private(set) var status = L10n.string("停止中")
  @Published private(set) var connected = false
  @Published private(set) var connecting = false
  @Published private(set) var receiveMegabitsPerSecond = 0.0
  @Published private(set) var inputLatencyMedianText = "—"
  @Published private(set) var inputLatencyP95Text = "—"
  @Published private(set) var remoteName = ""
  @Published private(set) var receivedStream: StreamStart?
  @Published private(set) var aspectRatio: CGFloat = 16.0 / 9.0
  @Published private(set) var screenPermissionGranted = false
  @Published private(set) var inputPostingPermissionGranted = false
  @Published private(set) var importantNotice: String?
  @Published private(set) var displayTransitioning = false
  @Published private(set) var framesPerSecond = 0.0
  @Published private(set) var latencyMedianText = "—"
  @Published private(set) var latencyP95Text = "—"
  @Published private(set) var decodeMedianText = "—"
  @Published private(set) var decodeP95Text = "—"
  @Published private(set) var displayMedianText = "—"
  @Published private(set) var displayP95Text = "—"
  @Published private(set) var senderFPS = 0.0
  @Published private(set) var senderLatencyMedianText = "—"
  @Published private(set) var senderLatencyP95Text = "—"
  @Published var overlayVisible = false
  @Published private(set) var approvalSAS: String?
  var onApprovalRequested: (() -> Void)?
  var onInterfaceSelection: ((String) -> Void)?
  @Published private(set) var availableDisplays: [DisplayDescriptor] = []
  @Published private(set) var selectedDisplay: DisplaySelection?

  private let bootstrapQueue = DispatchQueue(label: "com.mtkg.macRemote.bootstrap")
  private let discoveryQueue = DispatchQueue(label: "com.mtkg.macRemote.discovery", qos: .utility)
  private let interfaceInventoryQueue = DispatchQueue(label: "com.mtkg.macRemote.interface-inventory", qos: .utility)
  private let beaconQueue = DispatchQueue(label: "com.mtkg.macRemote.beacons", qos: .utility)
  private let acceptQueue = DispatchQueue(label: "com.mtkg.macRemote.accept", qos: .userInitiated)
  private let connectionQueue = DispatchQueue(
    label: "com.mtkg.macRemote.connections", qos: .userInitiated, attributes: .concurrent)
  private let sendQueue = DispatchQueue(label: "com.mtkg.macRemote.send", qos: .userInitiated)
  private let displayQueue = DispatchQueue(label: "com.mtkg.macRemote.display", qos: .userInitiated)
  private let stateLock = NSLock()
  private let approvalLock = NSLock()
  private let peerLock = NSLock()
  private let permissionLock = NSLock()
  private let explorationLock = NSLock()
  private let inputQueueLock = NSLock()
  private let inputMetricsLock = NSLock()
  private let pendingInputSequenceLock = NSLock()
  private var inputQueue: [QueuedInputEvent] = []
  private var inputQueueGeneration: UInt64 = 0
  private var inputDrainScheduled = false
  private var clipboardPollTimer: DispatchSourceTimer?
  private var inputPostingPermissionTimer: DispatchSourceTimer?
  private var explorationTimer: DispatchSourceTimer?
  private var explorationSettleWorkItem: DispatchWorkItem?
  private var explorationState: InterfaceExplorationState
  private var explorationPeersByInterface: [String: DiscoveredPeer] = [:]
  private var clipboardPollingConnectionID: ObjectIdentifier?
  private var clipboardSyncState = ClipboardSyncState()
  private let clipboardPasteboard: ClipboardPasteboard
  private var activeRun = 0
  private var isActive = false
  private var beaconStopSemaphore: DispatchSemaphore?
  private var discoveryModeWakeSemaphore: DispatchSemaphore?
  private var acceptModeWakeSemaphore: DispatchSemaphore?
  private var beaconModeWakeSemaphore: DispatchSemaphore?
  private var tcpListeners: [SessionTCPListener] = []
  private var beaconListeners: [SessionBeaconListener] = []
  private var activeInterfaceCandidates: [LinkInterface] = []
  private var recordConnection: RecordConnection?
  private var socketTransport: SocketTransport?
  private var activeSockets: [ObjectIdentifier: SocketTransport] = [:]
  private var intentionalSockets: Set<ObjectIdentifier> = []
  private var identity: HandshakeIdentity?
  private var captureSender: ScreenCaptureSender?
  private var virtualDisplay: VirtualDisplay?
  private var virtualDisplayRun: Int?
  private var virtualDisplayOwnerKey: Data?
  private var virtualDisplayRequest: DisplayRequest?
  private var virtualDisplayGrace: VirtualDisplayGrace?
  private var connectedMainKey: Data?
  private var logicalMainDisplayID: UInt32?
  private var captureWaitID: UUID?
  private var captureWaitCancellation: (() -> Void)?
  private var peerNames: [Data: String] = [:]
  private var approvalSemaphore: DispatchSemaphore?
  private var approvalResult = false
  private var approvalID: UUID?
  private var secondaryClaimID: UUID?
  private var permissionSnapshot = false
  private var inputPostingPermissionSnapshot = false
  private var interfaceModeGeneration: UInt64 = 0
  private var configuredInterfaceName = NetworkInterfaceSelection.automaticName
  private var interfaceCandidateCache: [NetworkInterfaceCandidate] = []
  private var interfaceCandidateCacheUpdatedAt: UInt64 = 0
  private let identityService: String
  private let peerService: String
  private let beaconPort: UInt16
  private let tcpPort: UInt16
  private let beaconDestinationAddress: String?
  private let screenPermissionCheck: () -> Bool
  private let inputPostingPermissionCheck: () -> Bool
  private let inputPostingPermissionRequest: () -> Bool
  private let interfaceResolver: (String) throws -> [LinkInterface]
  private let interfaceCandidateResolver: () -> [NetworkInterfaceCandidate]
  private let tcpListenerFactory: (LinkInterface, UInt16) throws -> SessionTCPListener
  private let beaconListenerFactory: ([LinkInterface], Data, UInt16) throws -> SessionBeaconListener
  private let beaconBroadcaster: (Data, LinkInterface, UInt16, String?) throws -> Void
  private let identityStore: IdentityStoreProtocol
  private let allowsTestSessions: Bool
  private let videoLogger = Logger(subsystem: "com.mtkg.macRemote", category: "video")
  private var keychainReady = false
  private var mainStatistics = MainFrameStatistics(now: DispatchTime.now().uptimeNanoseconds)
  private var mainLogWindowStart = DispatchTime.now().uptimeNanoseconds
  private var mainDiagnosticReceived = 0
  private var mainDiagnosticAcked = 0
  private var connectGeneration: UInt64 = 0
  private var receivedVideoBytes: UInt64 = 0
  private var receiveRateWindowStart = DispatchTime.now().uptimeNanoseconds
  private var nextInputSequence: UInt64 = 1
  private var inputLatencyLedger = InputLatencyLedger(sampleCapacity: 50, pendingCapacity: 128)
  private var pendingSecondaryInputSequences: [(sequence: UInt64, replayedAt: UInt64)] = []
  let surfacePresenter = RemoteSurfacePresenter()
  private let inputReplayer = InputReplayer()
  private let audioPlayer = AudioPlayer()
  private let audioMuteController: SystemAudioMuteController
  /// Serializes every Secondary mute decision, so a late one never undoes a newer one.
  private let audioMuteQueue = DispatchQueue(label: "com.mtkg.macRemote.audio-mute-decision")
  private var audioSharingSnapshot = true
  private var secondaryAudioEnabledSnapshot = true

  init(
    identityService: String = "com.mtkg.macRemote.identity",
    peerService: String = "com.mtkg.macRemote.peer",
    beaconPort: UInt16 = Discovery.port,
    tcpPort: UInt16 = Discovery.tcpPort,
    beaconDestinationAddress: String? = nil,
    screenPermissionCheck: @escaping () -> Bool = CGPreflightScreenCaptureAccess,
    inputPostingPermissionCheck: @escaping () -> Bool = { canPostInputEvents() },
    inputPostingPermissionRequest: @escaping () -> Bool = { CGRequestPostEventAccess() },
    interfaceResolver: ((String) throws -> [LinkInterface])? = nil,
    interfaceCandidateResolver: (() -> [NetworkInterfaceCandidate])? = nil,
    tcpListenerFactory: ((LinkInterface, UInt16) throws -> SessionTCPListener)? = nil,
    beaconListenerFactory: (([LinkInterface], Data, UInt16) throws -> SessionBeaconListener)? = nil,
    beaconBroadcaster: ((Data, LinkInterface, UInt16, String?) throws -> Void)? = nil,
    explorationClock: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
    identityStore: IdentityStoreProtocol = IdentityStoreProvider.current,
    allowsTestSessions: Bool = false,
    clipboardPasteboard: ClipboardPasteboard? = nil,
    audioMuteController: SystemAudioMuteController? = nil
  ) {
    self.identityService = identityService
    self.peerService = peerService
    self.beaconPort = beaconPort
    self.tcpPort = tcpPort
    self.beaconDestinationAddress = beaconDestinationAddress
    self.screenPermissionCheck = screenPermissionCheck
    self.inputPostingPermissionCheck = inputPostingPermissionCheck
    self.inputPostingPermissionRequest = inputPostingPermissionRequest
    self.interfaceResolver = interfaceResolver ?? { try Self.resolveInterfaces($0) }
    self.interfaceCandidateResolver = interfaceCandidateResolver ?? { LinkInterface.systemCandidates() }
    self.tcpListenerFactory = tcpListenerFactory ?? {
      try TCPListener(interface: $0, port: $1)
    }
    self.beaconListenerFactory = beaconListenerFactory ?? {
      try BeaconListener(interfaces: $0, ownKey: $1, port: $2)
    }
    self.beaconBroadcaster = beaconBroadcaster ?? { data, interface, port, destination in
      try Discovery.broadcast(data, interface: interface, port: port, destinationAddress: destination)
    }
    self.explorationState = InterfaceExplorationState(clock: explorationClock)
    self.identityStore = identityStore
    self.allowsTestSessions = allowsTestSessions
    self.clipboardPasteboard =
      clipboardPasteboard
      ?? (IdentityStoreProvider.isTestHost
        ? MemoryClipboardPasteboard() : SystemClipboardPasteboard())
    self.audioMuteController =
      audioMuteController
      ?? (IdentityStoreProvider.isTestHost
        ? SystemAudioMuteController(backend: NoopAudioDeviceBackend())
        : SystemAudioMuteController())
    if !IdentityStoreProvider.isTestHost {
      self.audioMuteController.restorePendingOnLaunch()
    }
  }

  deinit {
    if let timer = explorationTimer {
      timer.setEventHandler {}
      timer.cancel()
    }
    if let timer = inputPostingPermissionTimer {
      let cancel = {
        timer.setEventHandler {}
        timer.cancel()
      }
      if Thread.isMainThread { cancel() } else { DispatchQueue.main.async(execute: cancel) }
    }
  }

  var approvalPresented: Binding<Bool> {
    Binding(
      get: { self.approvalSAS != nil },
      set: { if !$0 { self.resolveApproval(false) } })
  }

  var isExploring: Bool { explorationSecondsRemaining != nil }

  func refreshInterfaceOptions(savedName overrideName: String? = nil) {
    let savedName = overrideName ?? interfaceModeSnapshot().configuredName
    interfaceInventoryQueue.async { [weak self] in
      guard let self else { return }
      let candidates = self.interfaceCandidateResolver()
      self.stateLock.lock()
      self.interfaceCandidateCache = candidates
      self.interfaceCandidateCacheUpdatedAt = DispatchTime.now().uptimeNanoseconds
      self.stateLock.unlock()
      let options = NetworkInterfaceSelection.options(from: candidates, savedName: savedName)
      DispatchQueue.main.async { [weak self] in
        guard let self, self.interfaceOptions != options else { return }
        self.interfaceOptions = options
      }
    }
  }

  func interfaceKindTitle(for interfaceName: String) -> String? {
    interfaceKind(for: interfaceName)?.title
  }

  private func interfaceKind(for interfaceName: String) -> NetworkInterfaceKind? {
    stateLock.lock()
    defer { stateLock.unlock() }
    return interfaceCandidateCache.first(where: { $0.name == interfaceName }).flatMap {
      NetworkInterfaceSelection.effectiveKind(for: $0)
    }
  }

  func startExploration() {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in self?.startExploration() }
      return
    }
    let originalSelection = interfaceModeSnapshot().configuredName
    explorationLock.lock()
    guard !explorationState.isActive, Self.canStartExploration(connected: connected, connecting: connecting)
    else { explorationLock.unlock(); return }
    explorationState.start(originalSelection: originalSelection)
    explorationPeersByInterface.removeAll()
    explorationLock.unlock()
    explorationMessage = nil
    explorationSecondsRemaining = 60
    explorationSettleWorkItem?.cancel()
    let timer = DispatchSource.makeTimerSource(queue: .main)
    timer.schedule(deadline: .now() + 1, repeating: 1)
    timer.setEventHandler { [weak self] in self?.updateExplorationClock() }
    explorationTimer?.cancel()
    explorationTimer = timer
    timer.resume()
    signalInterfaceModeChanged()
  }

  static func canStartExploration(connected: Bool, connecting: Bool) -> Bool {
    !connected && !connecting
  }

  static func interfaceSelectionAfterSecondaryConnection(
    wasExploring: Bool, interfaceName: String
  ) -> String? {
    wasExploring ? interfaceName : nil
  }

  func adoptSecondaryConnectionInterface(_ interfaceName: String) {
    guard settings.role == .secondary else { return }
    explorationLock.lock()
    let wasExploring = explorationState.cancel() != nil
    explorationLock.unlock()
    if let selectedInterface = Self.interfaceSelectionAfterSecondaryConnection(
      wasExploring: wasExploring, interfaceName: interfaceName)
    {
      finishExploration(selectedInterfaceName: selectedInterface, message: nil)
    }
  }

  func cancelExploration() {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in self?.cancelExploration() }
      return
    }
    explorationLock.lock()
    let originalSelection = explorationState.cancel()
    explorationLock.unlock()
    guard let originalSelection else { return }
    finishExploration(selectedInterfaceName: originalSelection, message: nil)
  }

  private func updateExplorationClock() {
    explorationLock.lock()
    let update = explorationState.update()
    explorationLock.unlock()
    switch update {
    case .idle:
      explorationSecondsRemaining = nil
    case .exploring(let seconds):
      explorationSecondsRemaining = seconds
    case .found(let interfaceName):
      finishExploration(selectedInterfaceName: interfaceName, message: nil)
    case .timedOut(let originalSelection):
      finishExploration(
        selectedInterfaceName: originalSelection,
        message: L10n.string("相手が見つかりませんでした。両方の Mac で『探索』を押してください"))
    }
  }

  func noteExplorationPeer(_ peer: DiscoveredPeer, interface: LinkInterface) {
    guard let kind = interface.kind, peer.versionMatches else { return }
    explorationLock.lock()
    guard explorationState.isActive else { explorationLock.unlock(); return }
    explorationState.recordFound(interfaceName: interface.name, kind: kind)
    explorationLock.unlock()
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.explorationLock.lock()
      guard self.explorationState.isActive else { self.explorationLock.unlock(); return }
      self.explorationLock.unlock()
      self.explorationPeersByInterface[interface.name] = peer
      guard self.explorationSettleWorkItem == nil else { return }
      let item = DispatchWorkItem { [weak self] in self?.finishExplorationAfterDiscovery() }
      self.explorationSettleWorkItem = item
      DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: item)
    }
  }

  private func finishExplorationAfterDiscovery() {
    explorationLock.lock()
    let selectedInterfaceName = explorationState.finishFound()
    explorationLock.unlock()
    guard let selectedInterfaceName else { return }
    if let peer = explorationPeersByInterface[selectedInterfaceName] {
      peers.removeAll { $0.key == peer.key }
      peers.append(peer)
    }
    finishExploration(selectedInterfaceName: selectedInterfaceName, message: nil)
  }

  private func finishExploration(selectedInterfaceName: String, message: String?) {
    explorationLock.lock()
    _ = explorationState.cancel()
    explorationLock.unlock()
    explorationTimer?.setEventHandler {}
    explorationTimer?.cancel()
    explorationTimer = nil
    explorationSettleWorkItem?.cancel()
    explorationSettleWorkItem = nil
    explorationSecondsRemaining = nil
    explorationMessage = message
    explorationPeersByInterface.removeAll()
    settings.interfaceName = selectedInterfaceName
    stateLock.lock()
    configuredInterfaceName = selectedInterfaceName
    stateLock.unlock()
    onInterfaceSelection?(selectedInterfaceName)
    refreshInterfaceOptions()
    signalInterfaceModeChanged()
  }

  private func signalInterfaceModeChanged() {
    stateLock.lock()
    interfaceModeGeneration &+= 1
    let semaphores = [discoveryModeWakeSemaphore, acceptModeWakeSemaphore,
                      beaconModeWakeSemaphore].compactMap { $0 }
    stateLock.unlock()
    semaphores.forEach { $0.signal() }
  }

  private func interfaceModeSnapshot() -> (generation: UInt64, exploring: Bool, configuredName: String) {
    stateLock.lock()
    let generation = interfaceModeGeneration
    let configuredName = configuredInterfaceName
    stateLock.unlock()
    explorationLock.lock()
    let exploring = explorationState.isActive
    explorationLock.unlock()
    return (generation, exploring, configuredName)
  }

  func interfacesForCurrentMode(configuredName: String) throws -> [LinkInterface] {
    let mode = interfaceModeSnapshot()
    let configuredName = mode.configuredName.lowercased() == NetworkInterfaceSelection.automaticName
      ? configuredName : mode.configuredName
    let candidates = resolvedInterfaceCandidates()
    if mode.exploring {
      return NetworkInterfaceSelection.activeInterfaces(
        configuredName: configuredName, exploring: true, from: candidates).map { candidate in
          let kind = NetworkInterfaceSelection.effectiveKind(for: candidate)
          return LinkInterface(
            name: candidate.name,
            preferredIPv4Address: nil,
            kind: kind)
        }
    }
    return try interfaceResolver(configuredName).map { interface in
      guard let candidate = candidates.first(where: { $0.name == interface.name }) else {
        return interface
      }
      let kind = NetworkInterfaceSelection.effectiveKind(for: candidate)
      return LinkInterface(
        name: interface.name,
        preferredIPv4Address: NetworkInterfaceSelection.preferredIPv4Address(
          for: candidate, configuredName: configuredName),
        kind: kind)
    }
  }

  func start(settings: SessionSettings) {
    stop()
    self.settings = settings
    stateLock.lock()
    configuredInterfaceName = settings.interfaceName
    audioSharingSnapshot = settings.audioSharingEnabled
    secondaryAudioEnabledSnapshot = settings.audioSharingEnabled
    stateLock.unlock()
    audioPlayer.setEnabled(settings.audioSharingEnabled)
    refreshInterfaceOptions()
    if IdentityStoreProvider.isTestHost && !allowsTestSessions {
      status = L10n.string("テストホストでは停止中")
      return
    }
    screenPermissionGranted = false
    let hasInputPostingPermission = settings.role == .main || inputPostingPermissionCheck()
    setInputPostingPermissionSnapshot(hasInputPostingPermission)
    inputPostingPermissionGranted = hasInputPostingPermission
    setPermissionSnapshot(false)
    stateLock.lock()
    activeRun += 1
    let run = activeRun
    isActive = true
    let stopSemaphore = DispatchSemaphore(value: 0)
    let discoveryModeWakeSemaphore = DispatchSemaphore(value: 0)
    let acceptModeWakeSemaphore = DispatchSemaphore(value: 0)
    let beaconModeWakeSemaphore = DispatchSemaphore(value: 0)
    beaconStopSemaphore = stopSemaphore
    self.discoveryModeWakeSemaphore = discoveryModeWakeSemaphore
    self.acceptModeWakeSemaphore = acceptModeWakeSemaphore
    self.beaconModeWakeSemaphore = beaconModeWakeSemaphore
    stateLock.unlock()
    status = L10n.string(settings.role == .main ? "Secondaryを検索中" : "Secondary待機中")
    if settings.role == .secondary { scheduleInputPostingPermissionRefresh(run: run) }

    bootstrapQueue.async { [weak self] in
      guard let self else { return }
      do {
        let identity = try Self.loadIdentity(
          service: self.identityService, identityStore: self.identityStore)
        if let peers = try self.identityStore.load(service: self.peerService) {
          _ = try JSONDecoder().decode([PairedPeer].self, from: peers)
        }
        guard self.isRunActive(run) else { return }
        self.stateLock.lock()
        self.keychainReady = true
        self.stateLock.unlock()
        self.installIdentity(identity)
        let hasPermission = self.screenPermissionCheck()
        self.setPermissionSnapshot(hasPermission)
        DispatchQueue.main.async {
          guard self.isRunActive(run) else { return }
          self.screenPermissionGranted = hasPermission
        }
        self.startDiscovery(
          run: run, identity: identity, settings: settings, stopSemaphore: stopSemaphore,
          modeWakeSemaphore: discoveryModeWakeSemaphore)
        if settings.role == .secondary {
          self.startSecondary(
            run: run, identity: identity, settings: settings, stopSemaphore: stopSemaphore,
            acceptModeWakeSemaphore: acceptModeWakeSemaphore,
            beaconModeWakeSemaphore: beaconModeWakeSemaphore)
        }
      } catch {
        self.stateLock.lock()
        self.keychainReady = false
        self.stateLock.unlock()
        let status = (error as NSError).code
      self.publishStatus(L10n.format("キーチェーンにアクセスできませんでした（%lld）", Int64(status)), run: run)
      }
    }
  }

  func restart(settings: SessionSettings) {
    start(settings: settings)
  }

  func stop() {
    stopClipboardPolling()
    stopInputPostingPermissionRefresh()
    connectedInterfaceName = nil
    connectedInterfaceKind = nil
    explorationTimer?.setEventHandler {}
    explorationTimer?.cancel()
    explorationTimer = nil
    explorationSettleWorkItem?.cancel()
    explorationSettleWorkItem = nil
    explorationSecondsRemaining = nil
    explorationMessage = nil
    explorationLock.lock()
    _ = explorationState.cancel()
    explorationPeersByInterface.removeAll()
    explorationLock.unlock()
    connecting = false
    stateLock.lock()
    connectGeneration &+= 1
    interfaceModeGeneration &+= 1
    isActive = false
    activeRun += 1
    let listeners = tcpListeners
    let discoveryListeners = beaconListeners
    let sockets = Array(activeSockets.values)
    intentionalSockets.removeAll()
    let sender = captureSender
    let connection = recordConnection
    let wasMain = settings.role == .main
    let display = virtualDisplay
    let cancelCaptureWait = captureWaitCancellation
    let stopSemaphore = beaconStopSemaphore
    let modeSemaphores = [discoveryModeWakeSemaphore, acceptModeWakeSemaphore,
                          beaconModeWakeSemaphore].compactMap { $0 }
    beaconStopSemaphore = nil
    discoveryModeWakeSemaphore = nil
    acceptModeWakeSemaphore = nil
    beaconModeWakeSemaphore = nil
    tcpListeners.removeAll()
    beaconListeners.removeAll()
    activeInterfaceCandidates.removeAll()
    recordConnection = nil
    socketTransport = nil
    activeSockets.removeAll()
    captureSender = nil
    virtualDisplay = nil
    virtualDisplayRun = nil
    virtualDisplayOwnerKey = nil
    virtualDisplayRequest = nil
    virtualDisplayGrace = nil
    connectedMainKey = nil
    captureWaitCancellation = nil
    captureWaitID = nil
    keychainReady = false
    identity = nil
    stateLock.unlock()
    stopSemaphore?.signal()
    stopSemaphore?.signal()
    stopSemaphore?.signal()
    modeSemaphores.forEach { $0.signal() }

    resetInputQueue()
    if wasMain, let connection {
      sendQueue.async {
        try? connection.send(
          .input, InputEvent.allKeysUp(timestamp: DispatchTime.now().uptimeNanoseconds).encoded)
      }
    }
    inputReplayer.suspend(timestamp: DispatchTime.now().uptimeNanoseconds)

    listeners.forEach { $0.close() }
    discoveryListeners.forEach { $0.close() }
    for socket in sockets { socket.close() }
    sender?.stop()
    audioPlayer.stop()
    endSecondaryAudioMuting()
    cancelCaptureWait?()
    display?.destroy()
    cancelApproval()
    connected = false
    connecting = false
    displayTransitioning = false
    surfacePresenter.clear()
    receivedStream = nil
    availableDisplays = []
    selectedDisplay = nil
    importantNotice = nil
    remoteName = ""
    resetStatistics()
    peers = []
    peerLock.lock()
    peerNames.removeAll()
    peerLock.unlock()
    status = L10n.string("停止中")
  }

  func requestScreenPermission() {
    screenPermissionGranted = CGRequestScreenCaptureAccess()
    setPermissionSnapshot(screenPermissionGranted)
    if screenPermissionGranted {
      status = connected ? L10n.format("接続中: %@", remoteName)
        : L10n.string("画面収録を許可済み。Secondary待機中")
      stateLock.lock()
      let sender = captureSender
      stateLock.unlock()
      sender?.start()
    } else {
      status = L10n.string("システム設定で画面収録を許可してください")
    }
  }

  func requestInputPostingPermission() {
    let requestedPermission = inputPostingPermissionRequest()
    inputPostingPermissionGranted = requestedPermission || inputPostingPermissionCheck()
    setInputPostingPermissionSnapshot(inputPostingPermissionGranted)
    if !inputPostingPermissionGranted {
      status = L10n.string("システム設定でキーとマウスの操作を許可してください")
      if let settingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
      {
        NSWorkspace.shared.open(settingsURL)
      }
    } else {
      status = connected ? L10n.format("接続中: %@", remoteName)
        : L10n.string("キーとマウスの操作を許可済み")
      if let connection = currentConnection().0 {
        self.sendQueue.async {
          try? connection.send(
            .control, ControlMessage.notice("キーとマウスの操作の許可が有効です").encoded)
        }
      }
    }
    if inputPostingPermissionGranted {
      stopInputPostingPermissionRefresh()
    } else {
      scheduleInputPostingPermissionRefresh(run: currentRun())
    }
  }

  func dismissImportantNotice() { importantNotice = nil }

  private var hasInputPostingPermission: Bool {
    permissionLock.lock()
    defer { permissionLock.unlock() }
    return inputPostingPermissionSnapshot
  }

  private func setInputPostingPermissionSnapshot(_ value: Bool) {
    permissionLock.lock()
    inputPostingPermissionSnapshot = value
    permissionLock.unlock()
  }

  private func stopInputPostingPermissionRefresh() {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in self?.stopInputPostingPermissionRefresh() }
      return
    }
    guard let timer = inputPostingPermissionTimer else { return }
    inputPostingPermissionTimer = nil
    timer.setEventHandler {}
    timer.cancel()
  }

  private func scheduleInputPostingPermissionRefresh(run: Int) {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in self?.scheduleInputPostingPermissionRefresh(run: run) }
      return
    }
    guard isRunActive(run), settings.role == .secondary, !hasInputPostingPermission,
      inputPostingPermissionTimer == nil
    else { return }
    let timer = DispatchSource.makeTimerSource(queue: .main)
    timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(100))
    timer.setEventHandler { [weak self] in
      guard let self else { return }
      guard self.inputPostingPermissionTimer === timer else { return }
      guard self.isRunActive(run), self.settings.role == .secondary else {
        self.stopInputPostingPermissionRefresh()
        return
      }
      let trusted = self.inputPostingPermissionCheck()
      let previous = self.hasInputPostingPermission
      self.setInputPostingPermissionSnapshot(trusted)
      self.inputPostingPermissionGranted = trusted
      if trusted != previous, let connection = self.currentConnection().0 {
        self.sendQueue.async {
          try? connection.send(
            .control, ControlMessage.notice("キーとマウスの操作の許可が有効です").encoded)
        }
      }
      if trusted {
        if self.status == L10n.string("キーとマウスの操作を許可済み")
          || self.status == L10n.string("システム設定でキーとマウスの操作を許可してください") {
          self.status = self.connected ? L10n.format("接続中: %@", self.remoteName)
            : L10n.string("Secondary待機中")
        }
        self.stopInputPostingPermissionRefresh()
      }
    }
    inputPostingPermissionTimer = timer
    timer.resume()
  }

  func sendInputEvent(_ event: InputEvent) {
    guard settings.role == .main, connected, !displayTransitioning else { return }
    stateLock.lock()
    let connection = recordConnection
    let run = activeRun
    stateLock.unlock()
    guard let connection else { return }
    let connectionID = ObjectIdentifier(connection)
    inputQueueLock.lock()
    let generation = inputQueueGeneration
    let queued = QueuedInputEvent(
      event: event, connectionID: connectionID, generation: generation)
    if case .pointer(_, .move, _, _, _, _) = event,
      let last = inputQueue.last,
      case .pointer(_, .move, _, _, _, _) = last.event,
      last.connectionID == connectionID, last.generation == generation
    {
      inputQueue[inputQueue.count - 1] = queued
    } else {
      inputQueue.append(queued)
    }
    let shouldSchedule = !inputDrainScheduled
    inputDrainScheduled = true
    inputQueueLock.unlock()
    if shouldSchedule {
      scheduleInputDrain(connection: connection, run: run, generation: generation)
    }
  }

  func setClipboardSharingEnabled(_ enabled: Bool) {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in self?.setClipboardSharingEnabled(enabled) }
      return
    }
    guard settings.clipboardSharingEnabled != enabled else { return }
    settings.clipboardSharingEnabled = enabled
    clipboardSyncState.refreshBaseline(changeCount: clipboardPasteboard.changeCount)
  }

  func setAudioSharingEnabled(_ enabled: Bool) {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in self?.setAudioSharingEnabled(enabled) }
      return
    }
    guard settings.audioSharingEnabled != enabled else { return }
    settings.audioSharingEnabled = enabled
    stateLock.lock()
    audioSharingSnapshot = enabled
    stateLock.unlock()
    audioPlayer.setEnabled(enabled)
    guard settings.role == .main, connected else { return }
    let (connection, run) = currentConnection()
    guard let connection else { return }
    sendQueue.async { [weak self] in
      guard let self, self.isRunActive(run) else { return }
      try? connection.send(.control, ControlMessage.setAudioEnabled(enabled).encoded)
    }
  }

  func releaseAllInput() {
    sendInputEvent(.allKeysUp(timestamp: DispatchTime.now().uptimeNanoseconds))
  }

  func toggleFullScreen() {
    guard settings.role == .main,
      let window = (NSApp.delegate as? MacRemoteAppDelegate)?.mainWindow
    else { return }
    guard connected || window.styleMask.contains(.fullScreen) else { return }
    window.toggleFullScreen(nil)
  }

  private func startClipboardPolling(connection: RecordConnection, run: Int) {
    DispatchQueue.main.async { [weak self] in
      guard let self, self.isRunActive(run) else { return }
      let connectionID = ObjectIdentifier(connection)
      guard self.clipboardPollingConnectionID != connectionID else { return }
      self.stopClipboardPolling()
      self.clipboardPollingConnectionID = connectionID
      self.clipboardSyncState.begin(changeCount: self.clipboardPasteboard.changeCount)
      let timer = DispatchSource.makeTimerSource(queue: .main)
      timer.schedule(deadline: .now() + .milliseconds(500), repeating: .milliseconds(500))
      timer.setEventHandler { [weak self] in
        guard let self, self.isRunActive(run),
          self.clipboardPollingConnectionID == connectionID
        else { return }
        switch self.clipboardSyncState.poll(
          pasteboard: self.clipboardPasteboard,
          enabled: self.settings.clipboardSharingEnabled)
        {
        case .unchanged, .ignored:
          break
        case .tooLarge:
          let notice = L10n.string("クリップボードが大きすぎるため送りませんでした")
          self.status = notice
          self.importantNotice = notice
        case .send(let message):
          self.sendQueue.async {
            do { try connection.send(.clipboard, message.encoded) } catch {
              if let socket = self.socket(for: connection, run: run) {
                socket.close()
                self.publishDisconnected(error: error, run: run, socket: socket)
              }
            }
          }
        }
      }
      self.clipboardPollTimer = timer
      timer.resume()
    }
  }

  private func stopClipboardPolling() {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in self?.stopClipboardPolling() }
      return
    }
    clipboardPollTimer?.cancel()
    clipboardPollTimer = nil
    clipboardPollingConnectionID = nil
    clipboardSyncState = ClipboardSyncState()
  }

  private func receiveClipboard(_ payload: Data, run: Int) throws {
    let message = try ClipboardMessage.decode(payload)
    try DispatchQueue.main.sync {
      guard isRunActive(run) else { throw RemoteError.authenticationFailed }
      _ = try clipboardSyncState.receive(
        message, pasteboard: clipboardPasteboard,
        enabled: settings.clipboardSharingEnabled)
    }
  }

  private func socket(for connection: RecordConnection, run: Int) -> SocketTransport? {
    stateLock.lock()
    defer { stateLock.unlock() }
    guard isActive, activeRun == run, recordConnection === connection else { return nil }
    return socketTransport
  }

  private func scheduleInputDrain(
    connection: RecordConnection, run: Int, generation: UInt64
  ) {
    sendQueue.async { [weak self] in
      guard let self else { return }
      self.drainInputQueue(connection: connection, run: run, generation: generation)
    }
  }

  private func drainInputQueue(
    connection: RecordConnection, run: Int, generation: UInt64
  ) {
    var sentCount = 0
    while true {
      inputQueueLock.lock()
      if inputQueueGeneration != generation {
        inputDrainScheduled = false
        let hasPending = !inputQueue.isEmpty
        inputQueueLock.unlock()
        let current = currentConnection()
        if hasPending, let nextConnection = current.0 {
          inputQueueLock.lock()
          let nextGeneration = inputQueueGeneration
          let shouldReschedule = !inputDrainScheduled && !inputQueue.isEmpty
          if shouldReschedule { inputDrainScheduled = true }
          inputQueueLock.unlock()
          if shouldReschedule {
            scheduleInputDrain(
              connection: nextConnection, run: current.1, generation: nextGeneration)
          }
        }
        return
      }
      guard let next = inputQueue.first else {
        inputDrainScheduled = false
        inputQueueLock.unlock()
        return
      }
      inputQueue.removeFirst()
      inputQueueLock.unlock()

      guard next.generation == generation,
        next.connectionID == ObjectIdentifier(connection), isRunActive(run),
        currentConnection().0 === connection
      else {
        resetInputQueue(ifGeneration: generation)
        return
      }
      var queuedSequence: UInt64?
      do {
        if case .key(_, _, true, _, _) = next.event {
          let sequence = nextInputSequence
          queuedSequence = sequence
          nextInputSequence &+= 1
          inputMetricsLock.lock()
          let sentAt = DispatchTime.now().uptimeNanoseconds
          inputLatencyLedger.recordSent(sequence: sequence, at: sentAt)
          inputMetricsLock.unlock()
          try connection.send(.control, ControlMessage.inputSequence(sequence).encoded)
        }
        try connection.send(.input, next.event.encoded)
      } catch {
        if let failedSequence = queuedSequence {
          inputMetricsLock.lock()
          inputLatencyLedger.cancel(sequence: failedSequence)
          inputMetricsLock.unlock()
        }
        resetInputQueue(ifGeneration: generation)
        stateLock.lock()
        let socket = recordConnection === connection ? socketTransport : nil
        stateLock.unlock()
        socket?.close()
        return
      }
      sentCount += 1
      if sentCount == 32 {
        scheduleInputDrain(connection: connection, run: run, generation: generation)
        return
      }
    }
  }

  private func resetInputQueue(ifGeneration generation: UInt64? = nil) {
    inputQueueLock.lock()
    if generation == nil || inputQueueGeneration == generation {
      inputQueueGeneration &+= 1
      inputQueue.removeAll()
      inputDrainScheduled = false
    }
    inputQueueLock.unlock()
  }

  private func currentConnection() -> (RecordConnection?, Int) {
    stateLock.lock()
    defer { stateLock.unlock() }
    return (recordConnection, activeRun)
  }

  func selectDisplay(_ selection: DisplaySelection) {
    guard settings.role == .main, connected,
      let list = try? DisplayList(displays: availableDisplays)
    else { return }
    let valid = DisplaySelectionResolver.valid(selection, in: list)
    selectedDisplay = valid
    displayTransitioning = true
    saveDisplayPreference(valid, list: list)
    resetInputQueue()
    let videoSettings = currentVideoSettings()
    sendQueue.async { [weak self] in
      guard let self else { return }
      let current = self.currentConnection()
      guard let connection = current.0, self.isRunActive(current.1) else { return }
      try? connection.send(
        .input, InputEvent.allKeysUp(timestamp: DispatchTime.now().uptimeNanoseconds).encoded)
      try? connection.send(.control, ControlMessage.setCompression(
        videoSettings.compression, bitRateMbps: videoSettings.bitRateMbps,
        maximumInFlight: videoSettings.maximumInFlight).encoded)
      try? connection.send(.control, ControlMessage.selectDisplay(valid).encoded)
    }
  }

  private var connectedInterfaceName: String?
  private var connectedInterfaceKind: NetworkInterfaceKind?

  private func currentVideoSettings() -> InitialVideoSettings {
    let mode = VideoCompressionPolicy.resolve(settings.compression, kind: connectedInterfaceKind)
    return (try? InitialVideoSettings(
      compression: mode, bitRateMbps: UInt32(settings.hevcBitrateMbps),
      maximumInFlight: UInt8(settings.maximumInFlight)))
      ?? .fallback
  }

  func updateCompression(_ requested: TileCompression, bitRateMbps: Int = 0,
                         maximumInFlight: Int? = nil) {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in
        self?.updateCompression(requested, bitRateMbps: bitRateMbps,
                                maximumInFlight: maximumInFlight)
      }
      return
    }
    guard settings.role == .main else { return }
    var updated = settings
    updated.compression = requested
    updated.hevcBitrateMbps = [0, 20, 50, 100].contains(bitRateMbps) ? bitRateMbps : 0
    if let maximumInFlight { updated.maximumInFlight = min(3, max(1, maximumInFlight)) }
    settings = updated
    let videoSettings = currentVideoSettings()
    if connected, let interfaceName = connectedInterfaceName {
      let modeName = videoSettings.compression == .hevc ? "HEVC"
        : (videoSettings.compression == .lz4 ? "LZ4" : L10n.string("none"))
      if let kind = connectedInterfaceKind ?? interfaceKind(for: interfaceName) {
        status = L10n.format("接続中（%@ — %@）。映像圧縮: %@", interfaceName, kind.title, modeName)
      } else {
        status = L10n.format("接続中（%@）。映像圧縮: %@", interfaceName, modeName)
      }
    }
    guard connected else { return }
    let (connection, run) = currentConnection()
    guard let connection else { return }
    sendQueue.async { [weak self] in
      guard let self, self.isRunActive(run) else { return }
      try? connection.send(.control, ControlMessage.setCompression(
        videoSettings.compression, bitRateMbps: videoSettings.bitRateMbps,
        maximumInFlight: videoSettings.maximumInFlight).encoded)
    }
  }

  private func saveDisplayPreference(_ selection: DisplaySelection, list: DisplayList) {
    guard let preference = DisplaySelectionResolver.preference(for: selection, in: list) else {
      return
    }
    let defaults = UserDefaults.standard
    switch preference {
    case .virtual:
      defaults.set(true, forKey: "lastDisplayVirtual")
    case .physical(let name, let width, let height):
      defaults.set(false, forKey: "lastDisplayVirtual")
      defaults.set(name, forKey: "lastDisplayName")
      defaults.set(width, forKey: "lastDisplayWidth")
      defaults.set(height, forKey: "lastDisplayHeight")
    }
  }

  private func previousDisplayPreference() -> DisplayPreference? {
    let defaults = UserDefaults.standard
    if defaults.bool(forKey: "lastDisplayVirtual") { return .virtual }
    guard let name = defaults.string(forKey: "lastDisplayName"),
      let width = defaults.object(forKey: "lastDisplayWidth") as? UInt32,
      let height = defaults.object(forKey: "lastDisplayHeight") as? UInt32
    else { return nil }
    return .physical(name: name, pixelWidth: width, pixelHeight: height)
  }

  func connect(to peer: DiscoveredPeer) {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in self?.connect(to: peer) }
      return
    }
    stateLock.lock()
    let isKeychainReady = keychainReady
    let attemptGeneration = connectGeneration
    stateLock.unlock()
    guard settings.role == .main, isKeychainReady, !connecting, !connected,
      peer.ready, peer.versionMatches else { return }
    if isExploring {
      finishExploration(selectedInterfaceName: peer.interfaceName, message: nil)
    }
    let candidateInterfaces = currentInterfaceCandidates()
    guard Self.peerIsAllowedForConnection(
      peer, configuredInterfaceName: settings.interfaceName, candidates: candidateInterfaces)
    else { return }
    let currentSettings = settings
    let isAutomatic = currentSettings.interfaceName.lowercased()
      == NetworkInterfaceSelection.automaticName
    let interface: LinkInterface
    if isAutomatic {
      guard let candidate = candidateInterfaces.first(where: { $0.name == peer.interfaceName })
      else {
        status = NetworkInterfaceSelection.noCableMessage
        return
      }
      interface = candidate
    } else {
      interface = LinkInterface(
        name: peer.interfaceName.isEmpty ? currentSettings.interfaceName : peer.interfaceName)
    }
    resetInputQueue()
    stopClipboardPolling()
    selectedDisplay = nil
    availableDisplays = []
    displayTransitioning = true
    importantNotice = nil
    connecting = true
    status = L10n.format("%@ に接続中", peer.name)
    videoLogger.info(
      "connect start generation=\(attemptGeneration, privacy: .public)"
    )
    connectedInterfaceName = interface.name
    connectedInterfaceKind = interface.kind ?? candidateInterfaces
      .first(where: { $0.name == interface.name })?.kind ?? interfaceKind(for: interface.name)
    let run = currentRun()
    let request: DisplayRequest
    do {
      request = try Self.displayRequest(for: NSScreen.main ?? NSScreen.screens.first)
    } catch {
      connectedInterfaceName = nil
      connectedInterfaceKind = nil
      connecting = false
      status = L10n.format("画面サイズを取得できませんでした: %@", error.localizedDescription)
      displayTransitioning = false
      return
    }
    connectionQueue.async { [weak self] in
      guard let self else { return }
      var socket: SocketTransport?
      do {
        let connectedSocket = try SocketTransport.connect(
          host: peer.address, port: self.tcpPort, interface: interface, timeout: 3)
        socket = connectedSocket
        guard self.trackSocket(
          connectedSocket, run: run, expectedConnectGeneration: attemptGeneration)
        else { return }
        let identity = try self.currentIdentity(run: run)
        let result = try Pairing.authenticate(
          socket: connectedSocket,
          identity: identity,
          role: "main",
          approve: { [weak self] sas in
            self?.requestApproval(sas, socket: connectedSocket) ?? false
          },
          peerNameForKey: { _ in peer.name },
          expectedPeerKey: peer.key,
          service: self.peerService,
          identityStore: self.identityStore)
        guard self.isRunActive(run) else {
          connectedSocket.close()
          self.untrackSocket(connectedSocket)
          return
        }
        guard
          self.installConnection(
            result.0, socket: connectedSocket, sender: nil, run: run,
            expectedConnectGeneration: attemptGeneration)
        else {
          self.untrackSocket(connectedSocket)
          return
        }
        try result.0.send(.control, ControlMessage.displayRequest(request).encoded)
        self.publishConnected(
          name: peer.name, run: run, socket: connectedSocket,
          expectedConnectGeneration: attemptGeneration, interfaceName: interface.name)
        self.receiveMain(connection: result.0, socket: connectedSocket, run: run)
      } catch {
        socket?.close()
        if let socket {
          self.publishDisconnected(error: error, run: run, socket: socket)
        } else {
          DispatchQueue.main.async {
            guard self.isRunActive(run),
              self.isConnectGenerationCurrent(attemptGeneration)
            else { return }
            self.returnToPeerList(error: error, userInitiated: false)
          }
        }
      }
    }
  }

  func disconnect() {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in self?.disconnect() }
      return
    }
    stateLock.lock()
    let socket = socketTransport
    let connection = recordConnection
    let wasConnecting = connecting
    var sockets = Array(activeSockets.values)
    if let socket, !sockets.contains(where: { $0 === socket }) { sockets.append(socket) }
    guard socket != nil || wasConnecting || !sockets.isEmpty else {
      stateLock.unlock()
      return
    }
    connectGeneration &+= 1
    for activeSocket in sockets {
      intentionalSockets.insert(ObjectIdentifier(activeSocket))
    }
    stateLock.unlock()

    cancelApproval()
    if let socket, let connection {
      sendQueue.async {
        try? connection.send(.control, ControlMessage.bye("user").encoded)
        socket.close()
      }
      for activeSocket in sockets where activeSocket !== socket { activeSocket.close() }
    } else {
      sockets.forEach { $0.close() }
      stateLock.lock()
      for activeSocket in sockets {
        let identifier = ObjectIdentifier(activeSocket)
        activeSockets.removeValue(forKey: identifier)
        intentionalSockets.remove(identifier)
        if socketTransport === activeSocket {
          socketTransport = nil
          recordConnection = nil
          captureSender = nil
        }
      }
      stateLock.unlock()
      inputReplayer.suspend(timestamp: DispatchTime.now().uptimeNanoseconds)
      returnToPeerList(error: nil, userInitiated: true)
    }
  }

  private static func isPeerRequestedDisconnect(_ error: Error) -> Bool {
    error is PeerRequestedDisconnect || (error as? RemoteError) == .peerRequestedDisconnect
  }

  func resolveApproval(_ approved: Bool) {
    approvalLock.lock()
    guard let semaphore = approvalSemaphore else {
      approvalLock.unlock()
      return
    }
    let resolvedID = approvalID
    approvalResult = approved
    approvalSemaphore = nil
    approvalLock.unlock()
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.approvalLock.lock()
      let isCurrent = self.approvalID == resolvedID
      self.approvalLock.unlock()
      if isCurrent { self.approvalSAS = nil }
    }
    semaphore.signal()
  }

  private func cancelApproval() { resolveApproval(false) }

  private static func resolveInterfaces(_ configuredName: String) throws -> [LinkInterface] {
    if configuredName.lowercased() == NetworkInterfaceSelection.automaticName {
      let selected = NetworkInterfaceSelection.select(
        configuredName: configuredName, from: LinkInterface.systemCandidates())
      guard !selected.isEmpty else {
        throw NSError(domain: "NetworkInterface", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: NetworkInterfaceSelection.noCableMessage])
      }
      return selected.map { candidate in
        LinkInterface(
          name: candidate.name,
          preferredIPv4Address: NetworkInterfaceSelection.preferredIPv4Address(
            for: candidate, configuredName: configuredName),
          kind: NetworkInterfaceSelection.effectiveKind(for: candidate))
      }
    }
    let interface = LinkInterface(name: configuredName)
    try interface.validate()
    return [interface]
  }
  private static func interfaceSignature(_ interface: LinkInterface) -> String {
    "\(interface.name)#\(interface.index)=\(interface.ipv4Address() ?? "-")/\(interface.broadcastIPv4Address() ?? "-")|\(interface.preferredIPv4Address ?? "-")|\(interface.kind?.rawValue ?? "-")"
  }
  static func isCurrentCandidate(_ interfaceName: String, candidateNames: Set<String>) -> Bool {
    candidateNames.contains(interfaceName)
  }
  static func peersOnCurrentCandidates(
    _ peers: [DiscoveredPeer], candidateNames: Set<String>
  ) -> [DiscoveredPeer] {
    peers.filter { isCurrentCandidate($0.interfaceName, candidateNames: candidateNames) }
  }
  static func orderedPeers(_ peers: [DiscoveredPeer]) -> [DiscoveredPeer] {
    peers.sorted {
      let nameOrder = $0.name.localizedCaseInsensitiveCompare($1.name)
      if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
      if $0.interfaceName != $1.interfaceName {
        return $0.interfaceName.localizedStandardCompare($1.interfaceName) == .orderedAscending
      }
      return $0.address.localizedStandardCompare($1.address) == .orderedAscending
    }
  }
  static func discoveredSecondary(
    from beacon: Beacon, address: String, interfaceName: String
  ) -> DiscoveredPeer? {
    guard beacon.role == "secondary", let key = Data(base64Encoded: beacon.key) else { return nil }
    return DiscoveredPeer(
      name: beacon.name, address: address, interfaceName: interfaceName,
      key: key, ready: beacon.ready, proto: beacon.proto)
  }
  private static func interfaceErrorMessage(_ configuredName: String, error: Error) -> String {
    configuredName.lowercased() == NetworkInterfaceSelection.automaticName
      ? NetworkInterfaceSelection.noCableMessage : error.localizedDescription
  }
  private static func noInterfaceMessage(_ configuredName: String) -> String {
    configuredName.lowercased() == NetworkInterfaceSelection.automaticName
      ? NetworkInterfaceSelection.noCableMessage
      : L10n.format("ネットワークインターフェース %@ を利用できません", configuredName)
  }
  private func publishStatusUnlessConnected(_ value: String, run: Int) {
    DispatchQueue.main.async { [weak self] in
      guard let self, self.isRunActive(run),
        !self.connected, !self.connecting else { return }
      self.status = value
    }
  }
  private static func waitingInterfaceStatus(
    _ interfaces: [LinkInterface], showUSBWarning: Bool
  ) -> String {
    let sorted = interfaces.sorted { $0.name < $1.name }
    guard !sorted.isEmpty else { return NetworkInterfaceSelection.noCableMessage }
    let label = sorted.map { interface in
      interface.kind.map { "\(interface.name) — \($0.title)" } ?? interface.name
    }.joined(separator: ", ")
    if sorted.contains(where: { $0.kind?.isLAN == true }) {
      return L10n.format("%@で待ち受け中。圧縮方式は Main の設定に従います", label)
    }
    guard showUSBWarning, !sorted.contains(where: { $0.name == "bridge0" }) else {
      return L10n.format("%@で待ち受け中", label)
    }
    return L10n.format("%@で待ち受け中。USB 接続のため速度が落ちることがあります", label)
  }
  private func currentInterfaceCandidates() -> [LinkInterface] {
    stateLock.lock()
    defer { stateLock.unlock() }
    return activeInterfaceCandidates
  }

  func activeInterfaceCandidatesSnapshot() -> [LinkInterface] {
    currentInterfaceCandidates()
  }

  private func resolvedInterfaceCandidates() -> [NetworkInterfaceCandidate] {
    interfaceInventoryQueue.sync {
      stateLock.lock()
      let cached = interfaceCandidateCache
      let updatedAt = interfaceCandidateCacheUpdatedAt
      stateLock.unlock()
      let now = DispatchTime.now().uptimeNanoseconds
      if !cached.isEmpty, now >= updatedAt, now - updatedAt < 1_000_000_000 {
        return cached
      }
      let candidates = interfaceCandidateResolver()
      stateLock.lock()
      interfaceCandidateCache = candidates
      interfaceCandidateCacheUpdatedAt = now
      stateLock.unlock()
      return candidates
    }
  }

  static func peerIsAllowedForConnection(
    _ peer: DiscoveredPeer, configuredInterfaceName: String, candidates: [LinkInterface]
  ) -> Bool {
    guard configuredInterfaceName.lowercased() == NetworkInterfaceSelection.automaticName else {
      return peer.interfaceName.lowercased() == configuredInterfaceName.lowercased()
    }
    guard let candidate = candidates.first(where: { $0.name == peer.interfaceName }) else {
      return false
    }
    guard candidate.name == "bridge0" else {
      return NetworkInterfaceSelection.isLinkLocalIPv4(peer.address)
        && candidate.preferredIPv4Address.map(NetworkInterfaceSelection.isLinkLocalIPv4) == true
    }
    return true
  }

  private func setActiveInterfaceCandidates(_ candidates: [LinkInterface], run: Int) {
    stateLock.lock()
    guard isActive, activeRun == run else { stateLock.unlock(); return }
    activeInterfaceCandidates = candidates
    stateLock.unlock()
  }

  private func startDiscovery(
    run: Int, identity: HandshakeIdentity, settings: SessionSettings,
    stopSemaphore: DispatchSemaphore, modeWakeSemaphore: DispatchSemaphore
  ) {
    discoveryQueue.async { [weak self] in
      guard let self else { return }
      var listener: SessionBeaconListener?
      var activeSignature: [String] = []
      var observations: [String: PeerObservation] = [:]
      var interfaces: [LinkInterface] = []
      var nextInterfaceRefresh = 0.0
      var lastModeGeneration: UInt64 = 0
      var nextMainBeaconBroadcast = 0.0
      while self.isRunActive(run) {
        let mode = self.interfaceModeSnapshot()
        if mode.generation != lastModeGeneration {
          lastModeGeneration = mode.generation
          nextInterfaceRefresh = 0
        }
        if listener == nil {
          do {
            let created = try self.beaconListenerFactory(
              interfaces, identity.publicKey, self.beaconPort)
            self.stateLock.lock()
            guard self.isActive && self.activeRun == run else {
              self.stateLock.unlock()
              created.close()
              return
            }
            listener = created
            self.beaconListeners = [created]
            self.stateLock.unlock()
            created.updateInterfaces(interfaces)
          } catch {
            self.publishStatusUnlessConnected(
              L10n.format("ビーコン受信を開始できません: %@", error.localizedDescription), run: run)
            _ = stopSemaphore.wait(timeout: .now() + 0.5)
            continue
          }
        }
        let now = ProcessInfo.processInfo.systemUptime
        if now >= nextInterfaceRefresh {
          nextInterfaceRefresh = now + 3
          do {
            interfaces = try self.interfacesForCurrentMode(
              configuredName: mode.configuredName)
            let signature = interfaces.map(Self.interfaceSignature).sorted()
            if signature != activeSignature {
              activeSignature = signature
              self.setActiveInterfaceCandidates(interfaces, run: run)
              listener?.updateInterfaces(interfaces)
              let currentNames = Set(interfaces.map(\.name))
              observations = observations.filter {
                currentNames.contains($0.value.peer.interfaceName)
              }
              self.publishPeers(observations.values.map(\.peer), run: run)
              if interfaces.isEmpty {
                self.publishStatusUnlessConnected(
                  Self.noInterfaceMessage(mode.configuredName), run: run)
              } else if settings.role == .main {
                let interfaceLabels = interfaces.map { interface in
                  interface.kind.map { "\(interface.name) — \($0.title)" } ?? interface.name
                }
                self.publishStatusUnlessConnected(
                  L10n.format("Secondaryを検索中（%@）", interfaceLabels.joined(separator: ", ")),
                  run: run)
              }
            }
          } catch {
            interfaces = []
            self.setActiveInterfaceCandidates([], run: run)
            listener?.updateInterfaces([])
            activeSignature = []
            observations.removeAll()
            self.publishPeers([], run: run)
            self.publishStatusUnlessConnected(
              Self.interfaceErrorMessage(mode.configuredName, error: error), run: run)
          }
        }
        guard !interfaces.isEmpty else {
          _ = modeWakeSemaphore.wait(timeout: .now() + 0.5)
          continue
        }
        do {
          if settings.role == .main, self.interfaceModeSnapshot().exploring,
            ProcessInfo.processInfo.systemUptime >= nextMainBeaconBroadcast
          {
            nextMainBeaconBroadcast = ProcessInfo.processInfo.systemUptime + 1
            let beacon = Beacon(
              role: "main", name: Self.deviceName, key: identity.publicKey, ready: true)
            if let data = try? JSONEncoder().encode(beacon) {
              for interface in interfaces {
                try? self.beaconBroadcaster(
                  data, interface, self.beaconPort, self.beaconDestinationAddress)
              }
            }
          }
          if let (beacon, address, interfaceName) = try listener?.receiveNextWithInterface(timeout: 0.5),
            self.isRunActive(run) {
            guard let key = Data(base64Encoded: beacon.key), beacon.role != settings.role.rawValue
            else { continue }
            self.peerLock.lock()
            self.peerNames[key] = beacon.name
            self.peerLock.unlock()
            if settings.role == .main,
              let peer = Self.discoveredSecondary(
                from: beacon, address: address, interfaceName: interfaceName)
            {
              observations["\(beacon.key):\(interfaceName)"] = PeerObservation(
                peer: peer, lastSeen: ProcessInfo.processInfo.systemUptime)
              if mode.exploring,
                let interface = interfaces.first(where: { $0.name == interfaceName })
              {
                self.noteExplorationPeer(peer, interface: interface)
              }
            }
          }
          let observedAt = ProcessInfo.processInfo.systemUptime
          observations = observations.filter { observedAt - $0.value.lastSeen <= 4 }
          self.publishPeers(observations.values.map(\.peer), run: run)
        } catch {
          guard self.isRunActive(run) else { return }
          listener?.close()
          listener = nil
          self.stateLock.lock()
          if self.activeRun == run { self.beaconListeners.removeAll() }
          self.stateLock.unlock()
          self.publishStatusUnlessConnected(L10n.format("検索中: %@", error.localizedDescription), run: run)
          _ = stopSemaphore.wait(timeout: .now() + 0.5)
        }
      }
      listener?.close()
      self.stateLock.lock()
      if self.activeRun == run { self.beaconListeners.removeAll() }
      self.stateLock.unlock()
    }
  }
  private func startSecondary(
    run: Int, identity: HandshakeIdentity, settings: SessionSettings,
    stopSemaphore: DispatchSemaphore, acceptModeWakeSemaphore: DispatchSemaphore,
    beaconModeWakeSemaphore: DispatchSemaphore
  ) {
    acceptQueue.async { [weak self] in
      guard let self else { return }
      var listeners: [String: SessionTCPListener] = [:]
      var listenerErrors: [String: String] = [:]
      var listenerSignatures: [String: String] = [:]
      var nextInterfaceRefresh = 0.0
      var lastModeGeneration: UInt64 = 0
      defer {
        listeners.values.forEach { $0.close() }
        self.stateLock.lock()
        if self.activeRun == run { self.tcpListeners = [] }
        self.stateLock.unlock()
      }
      self.beaconQueue.async { [weak self] in
        self?.broadcastBeacons(run: run, identity: identity, settings: settings,
                               modeWakeSemaphore: beaconModeWakeSemaphore)
      }
      while self.isRunActive(run) {
        let mode = self.interfaceModeSnapshot()
        if mode.generation != lastModeGeneration {
          lastModeGeneration = mode.generation
          nextInterfaceRefresh = 0
        }
        let now = ProcessInfo.processInfo.systemUptime
        if now >= nextInterfaceRefresh {
          nextInterfaceRefresh = now + 3
          do {
            let interfaces = try self.interfacesForCurrentMode(
              configuredName: mode.configuredName)
            let desired = Dictionary(
              interfaces.map { ($0.name, Self.interfaceSignature($0)) },
              uniquingKeysWith: { first, _ in first })
            for name in Array(listeners.keys) {
              guard let listener = listeners[name] else { continue }
              if desired[name] != listenerSignatures[name] {
                listener.close()
                listeners.removeValue(forKey: name)
                listenerSignatures.removeValue(forKey: name)
              }
            }
            for name in Array(listenerErrors.keys) where desired[name] == nil {
              listenerErrors.removeValue(forKey: name)
            }
            for interface in interfaces where listeners[interface.name] == nil {
              do {
                listeners[interface.name] = try self.tcpListenerFactory(interface, self.tcpPort)
                listenerSignatures[interface.name] = desired[interface.name]
                listenerErrors.removeValue(forKey: interface.name)
              } catch {
                listenerErrors[interface.name] = error.localizedDescription
              }
            }
            self.stateLock.lock()
            guard self.isActive, self.activeRun == run else {
              self.stateLock.unlock()
              listeners.values.forEach { $0.close() }
              return
            }
            self.tcpListeners = Array(listeners.values)
            self.stateLock.unlock()
            let openedInterfaces = interfaces.filter { listeners[$0.name] != nil }
            let failures = listenerErrors.sorted { $0.key < $1.key }
              .map { "\($0.key): \($0.value)" }.joined(separator: ", ")
            if listeners.isEmpty {
              let message = failures.isEmpty
                ? Self.noInterfaceMessage(mode.configuredName)
                : L10n.format("待ち受けエラー: %@", failures)
              self.publishStatusUnlessConnected(message, run: run)
              _ = acceptModeWakeSemaphore.wait(timeout: .now() + 0.5)
              continue
            }
            let waitingStatus = Self.waitingInterfaceStatus(
              openedInterfaces,
              showUSBWarning: mode.configuredName.lowercased()
                == NetworkInterfaceSelection.automaticName)
            self.publishStatusUnlessConnected(
              failures.isEmpty ? waitingStatus
                : L10n.format("%@。待ち受けエラー: %@", waitingStatus, failures),
              run: run)
          } catch {
            listeners.values.forEach { $0.close() }
            listeners.removeAll()
            listenerErrors.removeAll()
            listenerSignatures.removeAll()
            self.stateLock.lock()
            if self.activeRun == run { self.tcpListeners = [] }
            self.stateLock.unlock()
            self.publishStatusUnlessConnected(
              Self.interfaceErrorMessage(mode.configuredName, error: error), run: run)
            _ = acceptModeWakeSemaphore.wait(timeout: .now() + 0.5)
            continue
          }
        }

        guard !listeners.isEmpty else {
          _ = acceptModeWakeSemaphore.wait(timeout: .now() + 0.5)
          continue
        }

        for (interfaceName, listener) in Array(listeners) {
          do {
            guard let socket = try listener.accept(timeout: 0.15) else { continue }
            let claimID = UUID()
            guard self.claimSecondaryConnection(claimID, run: run) else {
              socket.close()
              continue
            }
            guard self.trackSocket(socket, run: run) else {
              self.releaseSecondaryClaim(claimID)
              return
            }
            guard self.isRunActive(run) else {
              socket.close()
              self.releaseSecondaryClaim(claimID)
              return
            }
            self.connectionQueue.async { [weak self] in
              self?.handleSecondary(
                socket: socket, identity: identity, run: run, settings: settings,
                claimID: claimID, interfaceName: interfaceName)
            }
          } catch {
            guard self.isRunActive(run) else { return }
            self.publishStatusUnlessConnected(
              L10n.format("接続待機中 (%@): %@", interfaceName, error.localizedDescription), run: run)
            listener.close()
            listeners.removeValue(forKey: interfaceName)
            listenerSignatures.removeValue(forKey: interfaceName)
            listenerErrors[interfaceName] = error.localizedDescription
            self.stateLock.lock()
            if self.activeRun == run { self.tcpListeners = Array(listeners.values) }
            self.stateLock.unlock()
            _ = stopSemaphore.wait(timeout: .now() + 0.5)
            guard self.isRunActive(run) else { return }
            nextInterfaceRefresh = ProcessInfo.processInfo.systemUptime + 0.5
            break
          }
        }
      }
    }
  }
  private func handleSecondary(
    socket: SocketTransport, identity: HandshakeIdentity, run: Int, settings: SessionSettings,
    claimID: UUID, interfaceName: String
  ) {
    var sender: ScreenCaptureSender?
    var authenticatedMainKey: Data?
    var preserveVirtualDisplay = false
    var selectionAccepted = false
    var selectedVirtualForSession = false
    var activeCaptureState: SecondaryCaptureState?
    defer {
      stopClipboardPolling()
      inputReplayer.suspend(timestamp: DispatchTime.now().uptimeNanoseconds)
      sender?.stop()
      endSecondaryAudioMuting()
      socket.close()
      if !isInstalledSocket(socket) { untrackSocket(socket) }
      let currentlySelectedVirtual = activeCaptureState?.snapshot().0 == .virtual
      if selectionAccepted, let authenticatedMainKey,
        (currentlySelectedVirtual || activeCaptureState == nil && selectedVirtualForSession),
        ownsVirtualDisplay(ownerKey: authenticatedMainKey, run: run),
        let display = currentVirtualDisplay(run: run)
      {
        if preserveVirtualDisplay {
          scheduleVirtualDisplayExpiry(display: display, run: run)
        } else if let owned = takeVirtualDisplay(run: run) {
          owned.destroy()
        }
      }
      releaseSecondaryClaim(claimID)
    }
    do {
      let name = socket.remoteAddress ?? "Main"
      let result = try Pairing.authenticate(
        socket: socket,
        identity: identity,
        role: "secondary",
        approve: { [weak self] sas in self?.requestApproval(sas, socket: socket) ?? false },
        peerNameForKey: { [weak self] key in self?.remotePeerName(for: key) ?? name },
        service: peerService,
        identityStore: identityStore,
        onAuthenticatedPeerKey: { authenticatedMainKey = $0 })
      stateLock.lock()
      connectedMainKey = authenticatedMainKey
      stateLock.unlock()
      guard isRunActive(run) else {
        socket.close()
        untrackSocket(socket)
        return
      }
      let (requestChannel, requestPayload) = try result.0.receive()
      guard requestChannel == .control,
        case .displayRequest(let request) = try ControlMessage.decode(requestPayload)
      else { throw RemoteError.invalidRecord }
      let initialList = try currentDisplayList()
      stateLock.lock()
      logicalMainDisplayID = initialList.displays.first(where: \.isMain)?.id
      stateLock.unlock()
      try result.0.send(.control, ControlMessage.displayList(initialList).encoded)
      let displayMonitor = DisplayReconfigurationMonitor(
        connection: result.0, initialList: initialList,
        isActive: { [weak self] in self?.isRunActive(run) ?? false },
        makeList: { [weak self] in try? self?.currentDisplayList() })
      displayMonitor.start()
      defer { displayMonitor.stop() }
      let setup = try DisplayNegotiation.receiveSetup(over: result.0)
      var sessionSettings = settings
      sessionSettings.compression = setup.videoSettings.compression
      sessionSettings.hevcBitrateMbps = Int(setup.videoSettings.bitRateMbps)
      sessionSettings.maximumInFlight = Int(setup.videoSettings.maximumInFlight)
      sessionSettings.audioSharingEnabled = setup.audioEnabled
      stateLock.lock()
      secondaryAudioEnabledSnapshot = setup.audioEnabled
      stateLock.unlock()
      let requestedSelection = setup.selection
      selectionAccepted = true
      var selection = DisplaySelectionResolver.valid(requestedSelection, in: initialList)
      var requestedDisplay: SCDisplay?
      var requestedPixelSize: CGSize?
      if case .virtual = selection {
        do {
          let created: VirtualDisplay
          let reused = authenticatedMainKey.flatMap {
            self.takeReusableVirtualDisplay(ownerKey: $0, request: request, run: run)
          }
          if let reused {
            created = reused
          } else {
            takeVirtualDisplay(run: run)?.destroy()
            created = try VirtualDisplay(
              request: request, isCancelled: { !self.isRunActive(run) })
            guard installVirtualDisplay(
              created, run: run, ownerKey: authenticatedMainKey, request: request)
            else {
              created.destroy()
              throw VirtualDisplayError.cancelled
            }
          }
          let resultBox = DisplayResultBox()
          let semaphore = DispatchSemaphore(value: 0)
          let waitID = UUID()
          let waitTask = Task {
            do { resultBox.store(.success(try await created.waitForCaptureDisplay())) } catch {
              resultBox.store(.failure(error))
            }
            semaphore.signal()
          }
          guard installCaptureWait(waitTask, semaphore: semaphore, id: waitID, run: run) else {
            waitTask.cancel()
            throw VirtualDisplayError.cancelled
          }
          let waitResult = semaphore.wait(timeout: .now() + 6)
          clearCaptureWait(id: waitID)
          guard waitResult == .success, isRunActive(run), let result = resultBox.load() else {
            waitTask.cancel()
            throw VirtualDisplayError.captureDisplayTimeout
          }
          requestedDisplay = try result.get()
          requestedPixelSize = CGSize(
            width: CGFloat(request.width), height: CGFloat(request.height))
          selectedVirtualForSession = true
        } catch {
          if let display = takeVirtualDisplay(run: run) { display.destroy() }
          selection = DisplaySelectionResolver.initial(from: initialList, previous: nil)
          try result.0.send(
            .control, ControlMessage.notice("仮想ディスプレイを作成できないためメイン画面に切り替えます").encoded)
        }
      }
      if case .physical(let displayID) = selection {
        takeVirtualDisplay(run: run)?.destroy()
        let content = try tryAwaitShareableContent()
        requestedDisplay = content.displays.first(where: { $0.displayID == displayID })
        if requestedDisplay == nil {
          selection = DisplaySelectionResolver.initial(from: initialList, previous: nil)
          if case .physical(let fallbackID) = selection {
            requestedDisplay = content.displays.first(where: { $0.displayID == fallbackID })
          }
          try result.0.send(.control, ControlMessage.notice("選択した画面が見つからないためメイン画面に切り替えました").encoded)
        }
      }
      if !hasScreenPermission {
        try result.0.send(.control, ControlMessage.notice("画面収録の許可が必要です").encoded)
      }
      if !hasInputPostingPermission {
        try result.0.send(
          .control, ControlMessage.notice("キーとマウスの操作の許可が必要です").encoded)
      }
      guard isRunActive(run) else { throw VirtualDisplayError.cancelled }
      configureInputReplayer(
        display: requestedDisplay, pixelSize: requestedPixelSize)
      let createdSender = makeSecondarySender(
        connection: result.0, socket: socket, settings: sessionSettings, run: run,
        requestedDisplay: requestedDisplay, requestedDisplayScale: UInt32(request.scale),
        requestedPixelSize: requestedPixelSize)
      guard installConnection(result.0, socket: socket, sender: createdSender, run: run) else {
        createdSender.stop()
        throw VirtualDisplayError.cancelled
      }
      sender = createdSender
      publishConnected(name: name, run: run, socket: socket, interfaceName: interfaceName)
      if hasScreenPermission {
        createdSender.start()
      } else {
        publishStatus(L10n.string("画面収録の許可が必要です"), run: run)
      }
      if !hasInputPostingPermission {
        publishStatus(L10n.string("キーとマウスの操作の許可が必要です。映像のみ表示しています"), run: run)
      }
      let captureState = SecondaryCaptureState(selection: selection, sender: createdSender,
        compression: sessionSettings.compression, bitRateMbps: sessionSettings.hevcBitrateMbps,
        maximumInFlight: sessionSettings.maximumInFlight,
        audioEnabled: sessionSettings.audioSharingEnabled)
      activeCaptureState = captureState
      preserveVirtualDisplay = receiveSecondary(
        connection: result.0, socket: socket, captureState: captureState, request: request,
        initialList: initialList, settings: sessionSettings, run: run)
    } catch {
      socket.close()
      untrackSocket(socket)
      publishStatus(L10n.format("接続待機中: %@", error.localizedDescription), run: run)
    }
  }
  private func makeSecondarySender(
    connection: RecordConnection, socket: SocketTransport, settings: SessionSettings, run: Int,
    requestedDisplay: SCDisplay?, requestedDisplayScale: UInt32?, requestedPixelSize: CGSize?,
    initialFrameNumber: UInt32 = 0, initialAudioSequence: UInt64 = 0
  ) -> ScreenCaptureSender {
    ScreenCaptureSender(
      connection: connection,
      compression: settings.compression == .automatic ? .none : settings.compression,
      maximumInFlight: settings.maximumInFlight,
      hevcBitrateMbps: settings.hevcBitrateMbps,
      requestedDisplay: requestedDisplay,
      requestedDisplayScale: requestedPixelSize == nil
        ? nil : CGFloat(requestedDisplayScale ?? 1),
      requestedPixelSize: requestedPixelSize,
      initialFrameNumber: initialFrameNumber,
      audioEnabled: settings.audioSharingEnabled,
      initialAudioSequence: initialAudioSequence,
      onAudioStateChange: { [weak self] sender in
        self?.reevaluateSecondaryAudioMute(for: sender)
      },
      onBeforeVideoFrame: { [weak self] captureTime in
        guard let self else { return }
        self.pendingInputSequenceLock.lock()
        let count = self.pendingSecondaryInputSequences.prefix {
          $0.replayedAt <= captureTime
        }.count
        let sequences = Array(self.pendingSecondaryInputSequences.prefix(count))
        self.pendingSecondaryInputSequences.removeFirst(count)
        self.pendingInputSequenceLock.unlock()
        for item in sequences {
          try? connection.send(.control, ControlMessage.inputApplied(item.sequence).encoded)
        }
      },
      onStatistics: { [weak self] summary, fps in
        self?.publishStatistics(summary, fps: fps, run: run)
        let milliFPS = UInt32(max(0, min(Double(UInt32.max), (fps * 1_000).rounded())))
        try? connection.send(
          .control,
          ControlMessage.videoStatistics(
            fpsMilli: milliFPS,
            medianNanoseconds: summary.medianLatency,
            p95Nanoseconds: summary.p95Latency
          ).encoded)
      },
      onFailure: { [weak self] error in
        socket.close()
        self?.publishDisconnected(error: error, run: run, socket: socket)
      })
  }

  private func claimSecondaryConnection(_ id: UUID, run: Int) -> Bool {
    stateLock.lock()
    defer { stateLock.unlock() }
    guard isActive, activeRun == run, secondaryClaimID == nil else { return false }
    secondaryClaimID = id
    return true
  }

  private func releaseSecondaryClaim(_ id: UUID) {
    stateLock.lock()
    if secondaryClaimID == id { secondaryClaimID = nil }
    stateLock.unlock()
  }

  private func broadcastBeacons(
    run: Int, identity: HandshakeIdentity, settings: SessionSettings,
    modeWakeSemaphore: DispatchSemaphore
  ) {
    var interfaces: [LinkInterface] = []
    var nextInterfaceRefresh = 0.0
    var lastModeGeneration: UInt64 = 0
    while isRunActive(run) {
      let mode = interfaceModeSnapshot()
      if mode.generation != lastModeGeneration {
        lastModeGeneration = mode.generation
        nextInterfaceRefresh = 0
      }
      if ProcessInfo.processInfo.systemUptime >= nextInterfaceRefresh {
        nextInterfaceRefresh = ProcessInfo.processInfo.systemUptime + 3
        do {
          interfaces = try interfacesForCurrentMode(configuredName: mode.configuredName)
        } catch {
          interfaces = []
          publishStatusUnlessConnected(
            Self.interfaceErrorMessage(mode.configuredName, error: error), run: run)
        }
      }
      if !interfaces.isEmpty {
        do {
        let beacon = Beacon(
          role: "secondary", name: Self.deviceName, key: identity.publicKey,
          ready: hasScreenPermission)
        let data = try JSONEncoder().encode(beacon)
        for interface in interfaces {
          do {
            try beaconBroadcaster(data, interface, beaconPort, beaconDestinationAddress)
          } catch {
            publishStatusUnlessConnected(
              L10n.format("ビーコン送信エラー (%@): %@", interface.name, error.localizedDescription), run: run)
          }
        }
        } catch {
          publishStatusUnlessConnected(
            L10n.format("ビーコンを作成できませんでした: %@", error.localizedDescription), run: run)
        }
      }
      _ = modeWakeSemaphore.wait(timeout: .now() + 1)
    }
  }
  private func receiveSecondary(
    connection: RecordConnection, socket: SocketTransport, captureState: SecondaryCaptureState,
    request: DisplayRequest, initialList: DisplayList, settings: SessionSettings, run: Int
  ) -> Bool {
    let heartbeat = ConnectionHeartbeat()
    let heartbeatTimer = makeHeartbeatTimer(
      connection: connection, socket: socket, run: run, heartbeat: heartbeat, isMain: false,
      startImmediately: true)
    defer { heartbeatTimer.cancel() }
    defer {
      stopClipboardPolling()
      inputReplayer.suspend(timestamp: DispatchTime.now().uptimeNanoseconds)
    }
    startClipboardPolling(connection: connection, run: run)
    var secondaryLastRecord = "none"
    do {
      while isRunActive(run) {
        let (channel, payload) = try connection.receive()
        heartbeat.received()
        secondaryLastRecord = Self.describeRecord(channel, payload)
        if channel == .clipboard {
          try receiveClipboard(payload, run: run)
          continue
        }
        if channel == .input {
          guard let event = try? InputEvent.decode(payload) else {
            throw RemoteError.invalidRecord
          }
          guard isRunActive(run) else { continue }
          if hasInputPostingPermission { try inputReplayer.replay(event) }
          if case .key(_, _, true, _, _) = event {
            pendingInputSequenceLock.lock()
            if let sequence = pendingSecondaryInputSequence {
              if hasInputPostingPermission {
                if pendingSecondaryInputSequences.count >= 128 {
                  pendingSecondaryInputSequences.removeFirst()
                }
                pendingSecondaryInputSequences.append((sequence, DispatchTime.now().uptimeNanoseconds))
              }
              pendingSecondaryInputSequence = nil
            }
            pendingInputSequenceLock.unlock()
          }
          continue
        }
        guard channel == .control else { throw RemoteError.invalidRecord }
        switch try ControlMessage.decode(payload) {
        case .inputSequence(let sequence):
          pendingInputSequenceLock.lock()
          pendingSecondaryInputSequence = sequence
          pendingInputSequenceLock.unlock()
        case .ping(let value):
          try connection.send(.control, ControlMessage.pong(value).encoded)
        case .pong:
          break
        case .frameAck(let frame):
          captureState.acknowledge(frame)
          case .setCompression(let compression, let bitRateMbps, let maximumInFlight):
            guard settings.role == .secondary, compression != .automatic else {
              throw RemoteError.invalidRecord
            }
            captureState.setCompression(compression, bitRateMbps: Int(bitRateMbps),
                                        maximumInFlight: Int(maximumInFlight))
            let list = (try? currentDisplayList()) ?? initialList
            guard let currentSelection = captureState.snapshot().0 else {
              throw RemoteError.invalidRecord
            }
            let revision = captureState.request(currentSelection, list: list)
            var draftSettings = settings
            draftSettings.compression = compression
            draftSettings.hevcBitrateMbps = captureState.bitRateSnapshot()
            draftSettings.maximumInFlight = captureState.maximumInFlightSnapshot()
            draftSettings.audioSharingEnabled = captureState.audioEnabledSnapshot()
            let updatedSettings = draftSettings
            if captureState.hasPendingSelection() {
              displayQueue.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
                guard let self, captureState.accepts(revision), self.isRunActive(run) else { return }
                self.reconfigureSecondary(
                  requested: currentSelection, revision: revision, captureState: captureState,
                  request: request, list: list, connection: connection, socket: socket,
                  settings: updatedSettings, run: run)
              }
            } else {
              displayQueue.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
                guard let self, captureState.accepts(revision), self.isRunActive(run) else { return }
                self.reconfigureSecondaryVideo(
                  revision: revision, captureState: captureState, request: request,
                  connection: connection, socket: socket, settings: updatedSettings, run: run)
              }
            }
          case .requestKeyframe:
            captureState.senderSnapshot().requestKeyframe()
          case .setAudioEnabled(let enabled):
            guard settings.role == .secondary else { throw RemoteError.invalidRecord }
            stateLock.lock()
            secondaryAudioEnabledSnapshot = enabled
            stateLock.unlock()
            // The sender reports back once capture matches, and only then is output muted.
            captureState.setAudioEnabled(enabled)
        case .bye:
          throw PeerRequestedDisconnect()
        case .selectDisplay(let requested):
          let latestList = (try? currentDisplayList()) ?? initialList
          let revision = captureState.request(requested, list: latestList)
          var draftSettings = settings
          draftSettings.compression = captureState.compressionSnapshot()
          draftSettings.hevcBitrateMbps = captureState.bitRateSnapshot()
          draftSettings.maximumInFlight = captureState.maximumInFlightSnapshot()
          draftSettings.audioSharingEnabled = captureState.audioEnabledSnapshot()
          let updatedSettings = draftSettings
          displayQueue.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
            guard let self, captureState.accepts(revision), self.isRunActive(run) else { return }
            self.reconfigureSecondary(
              requested: captureState.snapshot().0 ?? requested, revision: revision,
              captureState: captureState, request: request, list: latestList,
              connection: connection, socket: socket, settings: updatedSettings, run: run)
          }
        default:
          throw RemoteError.invalidRecord
        }
      }
    } catch {
      videoLogger.error(
        "secondary disconnect error=\(String(describing: error), privacy: .public) lastRecord=\(secondaryLastRecord, privacy: .public)"
      )
      let unexpected = !Self.isPeerRequestedDisconnect(error)
      socket.close()
      captureState.senderSnapshot().stop()
      endSecondaryAudioMuting()
      publishDisconnected(error: error, run: run, socket: socket)
      return unexpected
    }
    return false
  }

  private func reconfigureSecondary(
    requested: DisplaySelection, revision: UInt64, captureState: SecondaryCaptureState,
    request: DisplayRequest, list: DisplayList, connection: RecordConnection,
    socket: SocketTransport, settings: SessionSettings, run: Int
  ) {
    guard captureState.accepts(revision), isRunActive(run), isInstalledSocket(socket) else { return }
    inputReplayer.suspend(timestamp: DispatchTime.now().uptimeNanoseconds)
    let previousSender = captureState.senderSnapshot()
    previousSender.stopAndWait()
    let nextFrameNumber = previousSender.nextFrameNumber
    let nextAudioSequence = previousSender.nextAudioSequenceNumber
    if let oldDisplay = takeVirtualDisplay(run: run) { oldDisplay.destroy() }
    guard captureState.accepts(revision), isRunActive(run), isInstalledSocket(socket) else { return }

    var selection = DisplaySelectionResolver.valid(requested, in: list)
    var display: SCDisplay?
    var pixelSize: CGSize?
    var createdVirtualDisplay: VirtualDisplay?
    if selection == .virtual {
      do {
        guard isInstalledSocket(socket) else { return }
        let virtual = try VirtualDisplay(
          request: request, isCancelled: { !self.isRunActive(run) })
        createdVirtualDisplay = virtual
        guard installVirtualDisplay(virtual, run: run, request: request, socket: socket) else {
          virtual.destroy()
          return
        }
        display = try waitForCaptureDisplay(virtual, run: run)
        guard isInstalledSocket(socket) else {
          discardVirtualDisplay(virtual, run: run)
          return
        }
        pixelSize = CGSize(width: CGFloat(request.width), height: CGFloat(request.height))
      } catch {
        if let virtual = createdVirtualDisplay { discardVirtualDisplay(virtual, run: run) }
        guard isInstalledSocket(socket) else { return }
        selection = DisplaySelectionResolver.initial(from: list, previous: nil)
        try? connection.send(
          .control,
          ControlMessage.notice("仮想ディスプレイを作成できないためメイン画面に切り替えます").encoded)
      }
    }
    if case .physical(let displayID) = selection {
      do {
        let content = try tryAwaitShareableContent()
        display = content.displays.first(where: { $0.displayID == displayID })
        if display == nil {
          selection = DisplaySelectionResolver.initial(from: list, previous: nil)
          if case .physical(let fallbackID) = selection {
            display = content.displays.first(where: { $0.displayID == fallbackID })
          }
          try? connection.send(
            .control, ControlMessage.notice("選択した画面が見つからないためメイン画面に切り替えました").encoded)
        }
      } catch {
        try? connection.send(.control, ControlMessage.notice("画面一覧の取得に失敗しました").encoded)
        return
      }
    }
    guard captureState.accepts(revision), isRunActive(run), isInstalledSocket(socket),
      let display else {
      if let createdVirtualDisplay { discardVirtualDisplay(createdVirtualDisplay, run: run) }
      return
    }
    configureInputReplayer(display: display, pixelSize: pixelSize)
    let sender = makeSecondarySender(
      connection: connection, socket: socket, settings: settings, run: run,
      requestedDisplay: display,
      requestedDisplayScale: pixelSize == nil ? nil : UInt32(request.scale),
      requestedPixelSize: pixelSize, initialFrameNumber: nextFrameNumber,
      initialAudioSequence: nextAudioSequence)
    captureState.replaceSender(sender)
    guard installConnection(
      connection, socket: socket, sender: sender, run: run, requireInstalledSocket: true)
    else {
      sender.stop()
      if let createdVirtualDisplay { discardVirtualDisplay(createdVirtualDisplay, run: run) }
      return
    }
    sender.start()
    captureState.markApplied(selection)
  }

  private func reconfigureSecondaryVideo(
    revision: UInt64, captureState: SecondaryCaptureState, request: DisplayRequest,
    connection: RecordConnection,
    socket: SocketTransport, settings: SessionSettings, run: Int
  ) {
    guard captureState.accepts(revision), isRunActive(run), isInstalledSocket(socket) else { return }
    let previous = captureState.senderSnapshot()
    let display = previous.captureDisplay
    let pixelSize = previous.capturePixelSize
    previous.stopAndWait()
    let nextFrame = previous.nextFrameNumber
    let nextAudioSequence = previous.nextAudioSequenceNumber
    guard captureState.accepts(revision), isRunActive(run), isInstalledSocket(socket) else { return }
    let sender = makeSecondarySender(
      connection: connection, socket: socket, settings: settings, run: run,
      requestedDisplay: display,
      requestedDisplayScale: pixelSize == nil ? nil : UInt32(request.scale),
      requestedPixelSize: pixelSize, initialFrameNumber: nextFrame,
      initialAudioSequence: nextAudioSequence)
    captureState.replaceSender(sender)
    guard installConnection(connection, socket: socket, sender: sender, run: run,
                            requireInstalledSocket: true)
    else { sender.stop(); return }
    sender.start()
  }

  private func configureInputReplayer(display: SCDisplay?, pixelSize: CGSize?) {
    let displayID = display?.displayID ?? CGMainDisplayID()
    let bounds = CGDisplayBounds(displayID)
    let mode = CGDisplayCopyDisplayMode(displayID)
    let width =
      pixelSize.map { Int($0.width) }
      ?? ScreenCaptureSender.pixelDimension(
        points: CGFloat(display?.width ?? Int(bounds.width)),
        modePixels: mode?.pixelWidth, requestedScale: nil)
    let height =
      pixelSize.map { Int($0.height) }
      ?? ScreenCaptureSender.pixelDimension(
        points: CGFloat(display?.height ?? Int(bounds.height)),
        modePixels: mode?.pixelHeight, requestedScale: nil)
    inputReplayer.configure(
      displayID: displayID, pixelWidth: UInt32(max(1, width)),
      pixelHeight: UInt32(max(1, height)))
  }

  private func waitForCaptureDisplay(_ display: VirtualDisplay, run: Int) throws -> SCDisplay {
    let result = DisplayResultBox()
    let semaphore = DispatchSemaphore(value: 0)
    let task = Task {
      do { result.store(.success(try await display.waitForCaptureDisplay())) } catch {
        result.store(.failure(error))
      }
      semaphore.signal()
    }
    guard semaphore.wait(timeout: .now() + 6) == .success, isRunActive(run),
      let resolved = result.load()
    else {
      task.cancel()
      throw VirtualDisplayError.captureDisplayTimeout
    }
    return try resolved.get()
  }

  private func receiveMain(connection: RecordConnection, socket: SocketTransport, run: Int) {
    let heartbeat = ConnectionHeartbeat()
    let heartbeatTimer = makeHeartbeatTimer(
      connection: connection, socket: socket, run: run, heartbeat: heartbeat, isMain: true,
      startImmediately: false)
    defer { heartbeatTimer.cancel() }
    var displayPool: IOSurfaceFramePool?
    var activeStream: StreamStart?
    var hevcDecoder: HEVCDecoder?
    var hevcFragments: [Data] = []
    var hevcFrame: UInt32?
    var hevcDiscardFrame: UInt32?
    var hevcNextIndex: UInt16 = 0
    var hevcKeyframe = false
    var hevcCaptureTime: UInt64 = 0
    var hevcRecovery = HEVCRecoveryState()
    let acknowledgeHEVC: (UInt32) -> Void = { [weak self] frame in
      self?.sendQueue.async { try? connection.send(.control, ControlMessage.frameAck(frame).encoded) }
    }
    let sendHEVCKeyframeRequest: () -> Void = { [weak self] in
      guard let self else { return }
      self.sendQueue.async { try? connection.send(.control, ControlMessage.requestKeyframe.encoded) }
    }
    let requestHEVCKeyframeIfNeeded: () -> Void = {
      guard hevcRecovery.markAwaitingKeyframe() else { return }
      sendHEVCKeyframeRequest()
    }
    var receivedInitialDisplayList = false
    defer {
      stopClipboardPolling()
      displayPool?.abortFrame()
      hevcDecoder?.invalidate()
      audioPlayer.stop()
    }
    var lastRecord = "none"
    do {
      while isRunActive(run) {
        let (channel, payload) = try connection.receive()
        heartbeat.received()
        lastRecord = Self.describeRecord(channel, payload)
        switch channel {
        case .clipboard:
          try receiveClipboard(payload, run: run)
        case .control:
          switch try ControlMessage.decode(payload) {
          case .inputApplied(let sequence):
            inputMetricsLock.lock()
            _ = inputLatencyLedger.recordApplied(sequence: sequence)
            inputMetricsLock.unlock()
          case .ping(let value):
            try connection.send(.control, ControlMessage.pong(value).encoded)
          case .pong:
            break
          case .streamStart(let stream):
            heartbeat.start()
            displayPool?.abortFrame()
            hevcDecoder?.invalidate()
            activeStream = stream
            if stream.compression == .hevc {
              displayPool = nil
              hevcDecoder = HEVCDecoder(width: Int(stream.width), height: Int(stream.height))
              hevcFragments.removeAll()
              hevcFrame = nil
              hevcDiscardFrame = nil
              hevcRecovery.reset()
            } else {
              guard stream.compression == .none || stream.compression == .lz4 else {
                throw RemoteError.invalidRecord
              }
              hevcDecoder = nil
              hevcFragments.removeAll()
              hevcFrame = nil
              hevcDiscardFrame = nil
              hevcRecovery.reset()
              displayPool = try IOSurfaceFramePool(stream: stream)
            }
            DispatchQueue.main.async { [weak self] in
              guard let self, self.isRunActive(run) else { return }
              self.receivedStream = stream
              self.aspectRatio = CGFloat(stream.width) / CGFloat(stream.height)
              self.displayTransitioning = false
            }
          case .videoStatistics(let fpsMilli, let median, let p95):
            DispatchQueue.main.async { [weak self] in
              guard let self, self.isRunActive(run) else { return }
              self.senderFPS = Double(fpsMilli) / 1_000
              self.senderLatencyMedianText = Self.milliseconds(median)
              self.senderLatencyP95Text = Self.milliseconds(p95)
            }
          case .notice(let notice):
            DispatchQueue.main.async { [weak self] in
              guard let self, self.isRunActive(run) else { return }
              let localizedMessage = L10n.peerNotice(notice.key, arguments: notice.arguments)
              self.status = localizedMessage
              let isPermissionNotice = notice.key == "キーとマウスの操作の許可が有効です"
                || notice.key == "キーとマウスの操作の許可が必要です"
              let isDisplayNotice = notice.key == "仮想ディスプレイを作成できないためメイン画面に切り替えます"
                || notice.key == "選択した画面が見つからないためメイン画面に切り替えました"
              if notice.arguments.isEmpty && (isPermissionNotice || isDisplayNotice) {
                self.importantNotice = notice.key == "キーとマウスの操作の許可が有効です"
                  ? nil : localizedMessage
              }
            }
          case .displayList(let list):
            let isInitialDisplayList = !receivedInitialDisplayList
            receivedInitialDisplayList = true
            var currentSelection: DisplaySelection?
            DispatchQueue.main.sync { [weak self] in
              guard let self, self.isRunActive(run) else { return }
              currentSelection = self.selectedDisplay
            }
            let decision = DisplayNegotiation.decision(
              list: list, previous: previousDisplayPreference(), current: currentSelection,
              isInitial: isInitialDisplayList)
            let selection = decision.selection
            DispatchQueue.main.sync { [weak self] in
              guard let self, self.isRunActive(run) else { return }
              self.availableDisplays = list.displays
              self.selectedDisplay = selection
              self.saveDisplayPreference(selection, list: list)
            }
            if decision.releaseAllKeys {
              DispatchQueue.main.async { [weak self] in
                guard let self, self.isRunActive(run) else { return }
                self.status = L10n.string("選択した画面が外れたためメイン画面に切り替えました")
                self.displayTransitioning = true
              }
            }
            if decision.shouldSend {
              resetInputQueue()
              DispatchQueue.main.sync { [weak self] in
                self?.displayTransitioning = true
              }
              var videoSettings = InitialVideoSettings.fallback
              var audioEnabled = true
              DispatchQueue.main.sync { [weak self] in
                guard let self, self.isRunActive(run) else { return }
                videoSettings = self.currentVideoSettings()
                audioEnabled = self.settings.audioSharingEnabled
              }
              try sendQueue.sync {
                try DisplayNegotiation.send(decision, over: connection,
                                            videoSettings: videoSettings,
                                            audioEnabled: isInitialDisplayList ? audioEnabled : nil)
              }
            }
            startClipboardPolling(connection: connection, run: run)
          case .bye:
            throw PeerRequestedDisconnect()
          default:
            throw RemoteError.invalidRecord
          }
        case .video:
          recordReceivedVideoBytes(payload.count)
          if activeStream?.compression == .hevc {
            guard let fragment = try? HEVCVideoFragment.decode(payload) else {
              throw RemoteError.invalidRecord
            }
            if fragment.index == 0 {
              if let incompleteFrame = hevcFrame, incompleteFrame != fragment.frame {
                acknowledgeHEVC(incompleteFrame)
                requestHEVCKeyframeIfNeeded()
              }
              hevcFragments.removeAll(keepingCapacity: true)
              hevcDiscardFrame = nil
              hevcFrame = fragment.frame
              hevcNextIndex = 0
              hevcKeyframe = fragment.isKeyframe
              hevcCaptureTime = fragment.captureTimeNanoseconds
              switch beginMainHEVCFrame(recovery: &hevcRecovery, frame: fragment.frame,
                                        isKeyframe: fragment.isKeyframe,
                                        requestKeyframe: sendHEVCKeyframeRequest) {
              case .decode:
                break
              case .resetAndDecode:
                guard let stream = activeStream else { throw RemoteError.invalidRecord }
                hevcDecoder?.invalidate()
                hevcDecoder = HEVCDecoder(width: Int(stream.width), height: Int(stream.height))
              case .discardAndRequestKeyframe:
                hevcDiscardFrame = fragment.frame
              case .discard:
                hevcDiscardFrame = fragment.frame
              case .reject:
                throw RemoteError.invalidRecord
              }
            }
            let assembledBytes = hevcFragments.reduce(0) { $0 + $1.count }
            guard hevcFrame == fragment.frame, fragment.index == hevcNextIndex,
              fragment.isKeyframe == hevcKeyframe,
              fragment.captureTimeNanoseconds == hevcCaptureTime,
              hevcNextIndex < 64,
              fragment.bytes.count <= 64 * 1024 * 1024 - assembledBytes
            else { throw RemoteError.invalidRecord }
            hevcFragments.append(fragment.bytes)
            hevcNextIndex &+= 1
            if fragment.isLast {
              if hevcDiscardFrame == fragment.frame {
                acknowledgeHEVC(fragment.frame)
                hevcFrame = nil
                hevcDiscardFrame = nil
                hevcFragments.removeAll(keepingCapacity: true)
                continue
              }
              let encoded = hevcFragments.reduce(into: Data()) { $0.append($1) }
              let decodeStart = DispatchTime.now().uptimeNanoseconds
              guard let hevcDecoder,
                let decoded = try? hevcDecoder.decode(encoded, isKeyframe: hevcKeyframe),
                let surface = decoded.surface
              else {
                acknowledgeHEVC(fragment.frame)
                requestHEVCKeyframeIfNeeded()
                hevcFrame = nil
                hevcFragments.removeAll(keepingCapacity: true)
                continue
              }
              let decodedAt = DispatchTime.now().uptimeNanoseconds
              recordMainFrame(decodeNanoseconds: decodedAt &- decodeStart)
              showFrame(surface, pixelBuffer: decoded.pixelBuffer, frame: fragment.frame, decodedAt: decodedAt,
                        connection: connection, socket: socket, run: run)
              hevcRecovery.didDecode(frame: fragment.frame)
              hevcFrame = nil
              hevcFragments.removeAll(keepingCapacity: true)
            }
            continue
          }
          guard let displayPool else { throw RemoteError.invalidRecord }
          let decodeStart = DispatchTime.now().uptimeNanoseconds
          let fragment = try VideoFragment.decode(payload)
          if let surface = try displayPool.apply(fragment) {
            let decodedAt = DispatchTime.now().uptimeNanoseconds
            recordMainFrame(decodeNanoseconds: decodedAt &- decodeStart)
            showFrame(
              surface, frame: fragment.frame, decodedAt: decodedAt,
              connection: connection, socket: socket, run: run)
          }
        case .audio:
          let packet = try AudioPacket.decode(payload)
          if isAudioSharingEnabledSnapshot {
            audioPlayer.enqueue(packet)
          }
        default:
          throw RemoteError.invalidRecord
        }
      }
    } catch {
      videoLogger.error(
        "main disconnect error=\(String(describing: error), privacy: .public) lastRecord=\(lastRecord, privacy: .public)"
      )
      socket.close()
      publishDisconnected(error: error, run: run, socket: socket)
    }
  }

  func beginMainHEVCFrame(
    recovery: inout HEVCRecoveryState, frame: UInt32, isKeyframe: Bool,
    requestKeyframe: () -> Void
  ) -> HEVCRecoveryState.Action {
    recovery.begin(frame: frame, isKeyframe: isKeyframe, requestKeyframe: requestKeyframe)
  }

  private static func describeRecord(_ channel: RecordChannel, _ payload: Data) -> String {
    if channel == .clipboard || channel == .input || channel == .audio {
      let kind = payload.first.map { String($0) } ?? "none"
      return "\(channel) len=\(payload.count) type=\(kind)"
    }
    let head = payload.prefix(24).map { String(format: "%02x", $0) }.joined()
    return "\(channel) len=\(payload.count) head=\(head)"
  }

  /// Mutes Secondary's output while the current sender captures audio that Main asked for, and
  /// unmutes it otherwise. Reports from senders that are no longer current are ignored, so a
  /// display change keeps the output muted while the new sender starts.
  private func reevaluateSecondaryAudioMute(for sender: ScreenCaptureSender) {
    audioMuteQueue.async { [weak self, weak sender] in
      guard let self, let sender else { return }
      self.stateLock.lock()
      let isCurrent = self.captureSender === sender
      let wanted = self.secondaryAudioEnabledSnapshot
      self.stateLock.unlock()
      guard isCurrent else { return }
      if wanted && sender.isAudioCaptureActive {
        self.audioMuteController.beginMuting()
      } else {
        self.audioMuteController.endMuting()
      }
    }
  }

  /// Restores Secondary's output at the end of a session. Call after stopping the sender, so a
  /// decision still queued for it sees capture inactive and cannot mute again.
  private func endSecondaryAudioMuting() {
    audioMuteQueue.sync { audioMuteController.endMuting() }
  }

  private var isAudioSharingEnabledSnapshot: Bool {
    stateLock.lock()
    defer { stateLock.unlock() }
    return audioSharingSnapshot
  }

  private func makeHeartbeatTimer(
    connection: RecordConnection, socket: SocketTransport, run: Int,
    heartbeat: ConnectionHeartbeat, isMain: Bool, startImmediately: Bool
  ) -> DispatchSourceTimer {
    if startImmediately { heartbeat.start() }
    let timer = DispatchSource.makeTimerSource(queue: connectionQueue)
    timer.schedule(deadline: .now() + 1, repeating: 1)
    timer.setEventHandler { [weak self] in
      guard let self, self.isRunActive(run) else { timer.cancel(); return }
      if heartbeat.timedOut {
        socket.close()
        return
      }
      if heartbeat.beginPing() {
        self.sendQueue.async {
          defer { heartbeat.finishPing() }
          do {
            try connection.send(
              .control, ControlMessage.ping(DispatchTime.now().uptimeNanoseconds).encoded)
          } catch {
            socket.close()
          }
        }
      }
      if isMain {
        DispatchQueue.main.async {
          self.updateReceiveRate()
          self.updateMainStatisticsIfNeeded()
          self.logMainStatisticsIfNeeded()
        }
      }
    }
    timer.resume()
    return timer
  }

  private func currentDisplayList() throws -> DisplayList {
    var count: UInt32 = 0
    guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else {
      throw RemoteError.invalidRecord
    }
    var ids = Array(repeating: CGDirectDisplayID(), count: Int(count))
    guard CGGetActiveDisplayList(count, &ids, &count) == .success else {
      throw RemoteError.invalidRecord
    }
    let screens = NSScreen.screens
    var displays: [DisplayDescriptor] = []
    stateLock.lock()
    let ownVirtualID = virtualDisplayRun == activeRun ? virtualDisplay?.displayID : nil
    let previousMainID = logicalMainDisplayID
    stateLock.unlock()
    let physicalIDs = ids.prefix(Int(count)).filter { $0 != ownVirtualID }
    let activeMainID = CGMainDisplayID()
    let preferredMainID = ownVirtualID == activeMainID ? previousMainID : activeMainID
    let mainID =
      physicalIDs.contains(where: { $0 == preferredMainID })
      ? preferredMainID : physicalIDs.first
    if ownVirtualID == nil, let mainID {
      stateLock.lock()
      logicalMainDisplayID = mainID
      stateLock.unlock()
    }
    for id in physicalIDs {
      guard displays.count < DisplayList.maximumCount else { break }
      let mode = CGDisplayCopyDisplayMode(id)
      guard let mode else { continue }
      let screen = screens.first {
        ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
          == id
      }
      let rawName = screen?.localizedName ?? "Display \(id)"
      var nameBytes = Array(rawName.utf8.prefix(64))
      while String(bytes: nameBytes, encoding: .utf8) == nil { nameBytes.removeLast() }
      let name = String(bytes: nameBytes, encoding: .utf8) ?? "Display \(id)"
      displays.append(
        try DisplayDescriptor(
          id: id, pixelWidth: UInt32(mode.pixelWidth), pixelHeight: UInt32(mode.pixelHeight),
          isMain: id == mainID, name: name))
    }
    return try DisplayList(displays: displays)
  }

  private func tryAwaitShareableContent() throws -> SCShareableContent {
    let box = ResultBox<SCShareableContent>()
    let semaphore = DispatchSemaphore(value: 0)
    Task {
      do {
        box.store(
          .success(
            try await SCShareableContent.excludingDesktopWindows(
              false, onScreenWindowsOnly: true)))
      } catch { box.store(.failure(error)) }
      semaphore.signal()
    }
    guard semaphore.wait(timeout: .now() + 6) == .success else {
      throw VirtualDisplayError.captureDisplayTimeout
    }
    return try box.load()!.get()
  }

  private func showFrame(
    _ surface: IOSurface, pixelBuffer: CVPixelBuffer? = nil, frame: UInt32, decodedAt: UInt64, connection: RecordConnection,
    socket: SocketTransport, run: Int
  ) {
    guard isRunActive(run) else { return }
    surfacePresenter.display(surface, retaining: pixelBuffer) { [weak self] in
      guard let self else { return }
      let elapsed = DispatchTime.now().uptimeNanoseconds &- decodedAt
      self.mainStatistics.recordDisplay(nanoseconds: elapsed)
      self.inputMetricsLock.lock()
      let latencyValues = self.inputLatencyLedger.recordDisplay(
        at: DispatchTime.now().uptimeNanoseconds)
      let median = self.inputLatencyLedger.median
      let p95 = self.inputLatencyLedger.p95
      self.inputMetricsLock.unlock()
      if !latencyValues.isEmpty {
        self.inputLatencyMedianText = Self.milliseconds(median)
        self.inputLatencyP95Text = Self.milliseconds(p95)
      }
      self.updateMainStatisticsIfNeeded()
      let ackStartedAt = DispatchTime.now().uptimeNanoseconds
      self.sendQueue.async {
        do {
          try connection.send(.control, ControlMessage.frameAck(frame).encoded)
          DispatchQueue.main.async {
            guard self.isRunActive(run) else { return }
            let ackElapsed = DispatchTime.now().uptimeNanoseconds &- ackStartedAt
            self.mainStatistics.recordAck(nanoseconds: ackElapsed)
            self.mainDiagnosticAcked += 1
            self.updateMainStatisticsIfNeeded()
          }
        } catch {
          socket.close()
        }
      }
    }
  }

  private func requestApproval(_ sas: String, socket: SocketTransport) -> Bool {
    let semaphore = DispatchSemaphore(value: 0)
    let identifier = UUID()
    approvalLock.lock()
    guard approvalSemaphore == nil else {
      approvalLock.unlock()
      return false
    }
    approvalResult = false
    approvalSemaphore = semaphore
    approvalID = identifier
    approvalLock.unlock()
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.approvalLock.lock()
      let isCurrent = self.approvalID == identifier
      self.approvalLock.unlock()
      guard isCurrent else { return }
      self.approvalSAS = sas
      self.onApprovalRequested?()
    }
    let deadline = DispatchTime.now().uptimeNanoseconds + 60_000_000_000
    var didSignal = false
    while DispatchTime.now().uptimeNanoseconds < deadline {
      if semaphore.wait(timeout: .now() + 1) == .success {
        didSignal = true
        break
      }
      if socket.isPeerDisconnected() { break }
    }
    approvalLock.lock()
    let approved = didSignal && approvalID == identifier && approvalResult
    if approvalID == identifier {
      approvalSemaphore = nil
      approvalID = nil
    }
    approvalLock.unlock()
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.approvalLock.lock()
      let isCurrent = self.approvalID == nil
      self.approvalLock.unlock()
      if isCurrent { self.approvalSAS = nil }
    }
    return approved
  }

  private func recordMainFrame(decodeNanoseconds: UInt64) {
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.mainStatistics.recordFrame(decodeNanoseconds: decodeNanoseconds)
      self.mainDiagnosticReceived += 1
      self.updateMainStatisticsIfNeeded()
      self.logMainStatisticsIfNeeded()
    }
  }

  private func updateMainStatisticsIfNeeded() {
    let now = DispatchTime.now().uptimeNanoseconds
    guard let summary = mainStatistics.summaryIfReady(now: now) else { return }
    framesPerSecond = summary.framesPerSecond
    decodeMedianText = Self.milliseconds(summary.decodeMedian)
    decodeP95Text = Self.milliseconds(summary.decodeP95)
    displayMedianText = Self.milliseconds(summary.displayMedian)
    displayP95Text = Self.milliseconds(summary.displayP95)
    latencyMedianText = Self.milliseconds(summary.ackMedian)
    latencyP95Text = Self.milliseconds(summary.ackP95)
  }

  private func logMainStatisticsIfNeeded() {
    let now = DispatchTime.now().uptimeNanoseconds
    guard now &- mainLogWindowStart >= 5_000_000_000 else { return }
    videoLogger.info(
      "main5s received=\(self.mainDiagnosticReceived, privacy: .public) acked=\(self.mainDiagnosticAcked, privacy: .public) fps=\(self.framesPerSecond, privacy: .public) videoMbps=\(self.receiveMegabitsPerSecond, privacy: .public) inputMedian=\(self.inputLatencyMedianText, privacy: .public) inputP95=\(self.inputLatencyP95Text, privacy: .public)"
    )
    mainDiagnosticReceived = 0
    mainDiagnosticAcked = 0
    mainLogWindowStart = now
  }

  private var pendingSecondaryInputSequence: UInt64?

  private func recordReceivedVideoBytes(_ count: Int) {
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.receivedVideoBytes &+= UInt64(max(0, count))
    }
  }

  private func updateReceiveRate() {
    let now = DispatchTime.now().uptimeNanoseconds
    let elapsed = max(1, now &- receiveRateWindowStart)
    receiveMegabitsPerSecond = Double(receivedVideoBytes) * 8_000 / Double(elapsed)
    receivedVideoBytes = 0
    receiveRateWindowStart = now
  }

  private func remotePeerName(for key: Data?) -> String? {
    peerLock.lock()
    defer { peerLock.unlock() }
    guard let key else { return nil }
    return peerNames[key]
  }

  private var hasScreenPermission: Bool {
    permissionLock.lock()
    defer { permissionLock.unlock() }
    return permissionSnapshot
  }

  private func setPermissionSnapshot(_ value: Bool) {
    permissionLock.lock()
    permissionSnapshot = value
    permissionLock.unlock()
  }

  private func installIdentity(_ identity: HandshakeIdentity) {
    stateLock.lock()
    self.identity = identity
    stateLock.unlock()
  }

  private func currentIdentity(run: Int) throws -> HandshakeIdentity {
    stateLock.lock()
    defer { stateLock.unlock() }
    guard isActive, activeRun == run, let identity else { throw RemoteError.authenticationFailed }
    return identity
  }

  private func installConnection(
    _ connection: RecordConnection, socket: SocketTransport, sender: ScreenCaptureSender?, run: Int,
    expectedConnectGeneration: UInt64? = nil, requireInstalledSocket: Bool = false
  ) -> Bool {
    stateLock.lock()
    guard isActive, activeRun == run,
      expectedConnectGeneration == nil || connectGeneration == expectedConnectGeneration,
      !requireInstalledSocket || socketTransport === socket
    else {
      stateLock.unlock()
      socket.close()
      return false
    }
    recordConnection = connection
    socketTransport = socket
    captureSender = sender
    stateLock.unlock()
    return true
  }

  private func installVirtualDisplay(
    _ display: VirtualDisplay, run: Int, ownerKey: Data? = nil, request: DisplayRequest,
    socket: SocketTransport? = nil
  ) -> Bool {
    stateLock.lock()
    guard isActive, activeRun == run, virtualDisplay == nil,
      socket == nil || socketTransport === socket else {
      stateLock.unlock()
      return false
    }
    virtualDisplay = display
    virtualDisplayRun = run
    virtualDisplayOwnerKey = ownerKey ?? connectedMainKey
    virtualDisplayRequest = request
    virtualDisplayGrace = nil
    stateLock.unlock()
    return true
  }

  private func clearVirtualDisplay(run: Int) {
    stateLock.lock()
    if virtualDisplayRun == run {
      virtualDisplay = nil
      virtualDisplayRun = nil
      virtualDisplayOwnerKey = nil
      virtualDisplayRequest = nil
      virtualDisplayGrace = nil
    }
    stateLock.unlock()
  }

  private func discardVirtualDisplay(_ display: VirtualDisplay, run: Int) {
    stateLock.lock()
    if virtualDisplay === display, virtualDisplayRun == run {
      virtualDisplay = nil
      virtualDisplayRun = nil
      virtualDisplayOwnerKey = nil
      virtualDisplayRequest = nil
      virtualDisplayGrace = nil
    }
    stateLock.unlock()
    display.destroy()
  }

  private func takeVirtualDisplay(run: Int) -> VirtualDisplay? {
    stateLock.lock()
    defer { stateLock.unlock() }
    guard virtualDisplayRun == run else { return nil }
    let display = virtualDisplay
    virtualDisplay = nil
    virtualDisplayRun = nil
    virtualDisplayOwnerKey = nil
    virtualDisplayRequest = nil
    virtualDisplayGrace = nil
    return display
  }

  private func currentVirtualDisplay(run: Int) -> VirtualDisplay? {
    stateLock.lock()
    defer { stateLock.unlock() }
    guard virtualDisplayRun == run else { return nil }
    return virtualDisplay
  }

  private func ownsVirtualDisplay(ownerKey: Data, run: Int) -> Bool {
    stateLock.lock()
    defer { stateLock.unlock() }
    return virtualDisplayRun == run && virtualDisplayOwnerKey == ownerKey
  }

  private func takeReusableVirtualDisplay(
    ownerKey: Data, request: DisplayRequest, run: Int
  ) -> VirtualDisplay? {
    stateLock.lock()
    defer { stateLock.unlock() }
    guard isActive, activeRun == run, virtualDisplayRun == run,
      let grace = virtualDisplayGrace,
      grace.permitsReuse(
        by: ownerKey, request: request, at: DispatchTime.now().uptimeNanoseconds)
    else { return nil }
    virtualDisplayGrace = nil
    return virtualDisplay
  }

  private func scheduleVirtualDisplayExpiry(display: VirtualDisplay, run: Int) {
    stateLock.lock()
    let disconnectedAt = DispatchTime.now().uptimeNanoseconds
    guard let ownerKey = virtualDisplayOwnerKey, let request = virtualDisplayRequest else {
      stateLock.unlock()
      return
    }
    let grace = VirtualDisplayGrace(
      ownerKey: ownerKey, request: request, disconnectedAtNanoseconds: disconnectedAt)
    guard virtualDisplay === display, virtualDisplayRun == run else {
      stateLock.unlock()
      return
    }
    virtualDisplayGrace = grace
    stateLock.unlock()
    scheduleVirtualDisplayExpiry(display: display, run: run, grace: grace)
  }

  private func scheduleVirtualDisplayExpiry(
    display: VirtualDisplay, run: Int, grace: VirtualDisplayGrace
  ) {
    let now = DispatchTime.now().uptimeNanoseconds
    let remaining = grace.expiresAtNanoseconds > now
      ? grace.expiresAtNanoseconds - now : 0
    DispatchQueue.global(qos: .utility).asyncAfter(
      deadline: .now() + .nanoseconds(Int(min(remaining, UInt64(Int.max))))
    ) { [weak self, weak display] in
      guard let self, let display else { return }
      let now = DispatchTime.now().uptimeNanoseconds
      self.stateLock.lock()
      guard self.virtualDisplay === display, self.virtualDisplayRun == run,
        self.virtualDisplayGrace == grace
      else {
        self.stateLock.unlock()
        return
      }
      if !grace.isExpired(at: now) {
        self.stateLock.unlock()
        self.scheduleVirtualDisplayExpiry(display: display, run: run, grace: grace)
        return
      }
      self.virtualDisplay = nil
      self.virtualDisplayRun = nil
      self.virtualDisplayOwnerKey = nil
      self.virtualDisplayRequest = nil
      self.virtualDisplayGrace = nil
      self.stateLock.unlock()
      display.destroy()
    }
  }

  private func installCaptureWait(
    _ task: Task<Void, Never>, semaphore: DispatchSemaphore, id: UUID, run: Int
  ) -> Bool {
    stateLock.lock()
    guard isActive, activeRun == run else {
      stateLock.unlock()
      return false
    }
    captureWaitID = id
    captureWaitCancellation = {
      task.cancel()
      semaphore.signal()
    }
    stateLock.unlock()
    return true
  }

  private func clearCaptureWait(id: UUID) {
    stateLock.lock()
    if captureWaitID == id {
      captureWaitID = nil
      captureWaitCancellation = nil
    }
    stateLock.unlock()
  }

  private func trackSocket(
    _ socket: SocketTransport, run: Int, expectedConnectGeneration: UInt64? = nil
  ) -> Bool {
    stateLock.lock()
    defer { stateLock.unlock() }
    guard isActive, activeRun == run,
      expectedConnectGeneration == nil || connectGeneration == expectedConnectGeneration
    else {
      socket.close()
      return false
    }
    activeSockets[ObjectIdentifier(socket)] = socket
    return true
  }

  private func untrackSocket(_ socket: SocketTransport) {
    stateLock.lock()
    activeSockets.removeValue(forKey: ObjectIdentifier(socket))
    if socketTransport === socket {
      socketTransport = nil
      recordConnection = nil
      captureSender = nil
    }
    stateLock.unlock()
  }

  private func isInstalledSocket(_ socket: SocketTransport) -> Bool {
    stateLock.lock()
    defer { stateLock.unlock() }
    return socketTransport === socket
  }

  private func currentRun() -> Int {
    stateLock.lock()
    defer { stateLock.unlock() }
    return activeRun
  }

  private func isRunActive(_ run: Int) -> Bool {
    stateLock.lock()
    defer { stateLock.unlock() }
    return isActive && activeRun == run
  }

  private func isConnectGenerationCurrent(_ generation: UInt64) -> Bool {
    stateLock.lock()
    defer { stateLock.unlock() }
    return connectGeneration == generation
  }

  private func publishPeers(
    _ peers: [DiscoveredPeer], run: Int
  ) {
    DispatchQueue.main.async { [weak self] in
      guard let self, self.isRunActive(run) else { return }
      self.peers = Self.orderedPeers(peers)
    }
  }

  private func publishConnected(
    name: String, run: Int, socket: SocketTransport,
    expectedConnectGeneration: UInt64? = nil, interfaceName: String? = nil
  ) {
    DispatchQueue.main.async {
      self.stateLock.lock()
      let isCurrent = self.isActive && self.activeRun == run
        && self.socketTransport === socket
        && (expectedConnectGeneration == nil
          || self.connectGeneration == expectedConnectGeneration)
      self.stateLock.unlock()
      guard isCurrent else { return }
      self.resetStatistics()
      self.connecting = false
      self.connected = true
      self.remoteName = name
      self.explorationMessage = nil
      if self.settings.role == .main, let interfaceName {
        self.connectedInterfaceName = interfaceName
      }
      if let interfaceName {
        let kind = self.connectedInterfaceKind ?? self.interfaceKind(for: interfaceName)
        self.connectedInterfaceKind = kind
        let label = kind.map { "\(interfaceName) — \($0.title)" } ?? interfaceName
        if kind?.isLAN == true {
          let mode = VideoCompressionPolicy.resolve(
            self.settings.compression, kind: kind)
          let modeName = mode == .hevc ? "HEVC" : (mode == .lz4 ? "LZ4" : L10n.string("none"))
          self.status = L10n.format("接続中（%@）。映像圧縮: %@", label, modeName)
        } else if self.interfaceModeSnapshot().configuredName.lowercased()
          == NetworkInterfaceSelection.automaticName,
          kind == .usb
        {
          self.status = L10n.format("接続中（%@。USB 接続のため速度が落ちることがあります）", label)
        } else {
          self.status = L10n.format("接続中（%@）", label)
        }
        if self.settings.role == .secondary {
          self.adoptSecondaryConnectionInterface(interfaceName)
        }
      } else {
        self.status = L10n.string("接続中")
      }
      if self.settings.role == .secondary {
        self.status = L10n.string("接続中。映像の設定: Main に従う")
      }
    }
  }

  func returnToPeerList(error: Error?, userInitiated: Bool) {
    connected = false
    connecting = false
    connectedInterfaceName = nil
    connectedInterfaceKind = nil
    displayTransitioning = false
    remoteName = ""
    importantNotice = nil
    availableDisplays = []
    selectedDisplay = nil
    receivedStream = nil
    surfacePresenter.clear()
    resetStatistics()
    if userInitiated {
      status = L10n.string("切断されました")
    } else if let error {
      status = L10n.format("切断されました: %@", error.localizedDescription)
    } else {
      status = L10n.string("切断されました")
    }
  }

  private func publishDisconnected(
    error: Error, run: Int, socket: SocketTransport, line: Int = #line
  ) {
    videoLogger.error(
      "publishDisconnected from line \(line, privacy: .public) error=\(String(describing: error), privacy: .public) socket=\(String(describing: ObjectIdentifier(socket)), privacy: .public) run=\(run, privacy: .public)"
    )
    DispatchQueue.main.async { [weak self] in
      guard let self, self.isRunActive(run) else { return }
      self.stateLock.lock()
      let identifier = ObjectIdentifier(socket)
      guard self.activeSockets[identifier] != nil || self.socketTransport === socket else {
        self.stateLock.unlock()
        return
      }
      self.activeSockets.removeValue(forKey: identifier)
      let intentional = self.intentionalSockets.remove(identifier) != nil
      let isCurrentSocket = self.socketTransport === socket
      guard isCurrentSocket || self.socketTransport == nil && self.connecting else {
        self.stateLock.unlock()
        return
      }
      if isCurrentSocket {
        self.recordConnection = nil
        self.socketTransport = nil
      }
      let sender = isCurrentSocket ? self.captureSender : nil
      if isCurrentSocket { self.captureSender = nil }
      let display: VirtualDisplay?
      if isCurrentSocket, self.virtualDisplayRun == run,
        self.settings.role != .secondary || intentional
          || Self.isPeerRequestedDisconnect(error)
      {
        display = self.virtualDisplay
        self.virtualDisplay = nil
        self.virtualDisplayRun = nil
        self.virtualDisplayOwnerKey = nil
        self.virtualDisplayRequest = nil
        self.virtualDisplayGrace = nil
      } else {
        display = nil
      }
      self.stateLock.unlock()
      self.stopClipboardPolling()
      sender?.stop()
      self.audioPlayer.stop()
      self.endSecondaryAudioMuting()
      self.inputReplayer.suspend(timestamp: DispatchTime.now().uptimeNanoseconds)
      self.resetInputQueue()
      display?.destroy()
      self.returnToPeerList(error: error, userInitiated: intentional)
    }
  }

  private func resetStatistics() {
    framesPerSecond = 0
    latencyMedianText = "—"
    latencyP95Text = "—"
    decodeMedianText = "—"
    decodeP95Text = "—"
    displayMedianText = "—"
    displayP95Text = "—"
    senderFPS = 0
    senderLatencyMedianText = "—"
    senderLatencyP95Text = "—"
    receiveMegabitsPerSecond = 0
    receivedVideoBytes = 0
    receiveRateWindowStart = DispatchTime.now().uptimeNanoseconds
    inputLatencyMedianText = "—"
    inputLatencyP95Text = "—"
    inputMetricsLock.lock()
    inputLatencyLedger.reset()
    inputMetricsLock.unlock()
    pendingInputSequenceLock.lock()
    pendingSecondaryInputSequences.removeAll(keepingCapacity: true)
    pendingSecondaryInputSequence = nil
    pendingInputSequenceLock.unlock()
    mainDiagnosticReceived = 0
    mainDiagnosticAcked = 0
    let now = DispatchTime.now().uptimeNanoseconds
    mainStatistics = MainFrameStatistics(now: now)
    mainLogWindowStart = now
  }

  private func publishStatus(_ message: String, run: Int? = nil) {
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      if let run, !self.isRunActive(run) { return }
      self.status = message
    }
  }

  private func publishStatistics(
    _ summary: ScreenCaptureSender.StatisticsSummary, fps: Double, run: Int
  ) {
    DispatchQueue.main.async { [weak self] in
      guard let self, self.isRunActive(run) else { return }
      self.framesPerSecond = fps
      self.latencyMedianText = Self.milliseconds(summary.medianLatency)
      self.latencyP95Text = Self.milliseconds(summary.p95Latency)
    }
  }

  private static func loadIdentity(
    service: String, identityStore: IdentityStoreProtocol
  ) throws -> HandshakeIdentity {
    if let raw = try identityStore.load(service: service),
      let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: raw)
    {
      return HandshakeIdentity(privateKey: key)
    }
    let key = Curve25519.KeyAgreement.PrivateKey()
    try identityStore.save(key.rawRepresentation, service: service)
    return HandshakeIdentity(privateKey: key)
  }

  static func displayRequest(
    pointWidth: CGFloat, pointHeight: CGFloat, backingScale: CGFloat, refreshRate: Int
  ) throws -> DisplayRequest {
    guard pointWidth.isFinite, pointHeight.isFinite, pointWidth >= 1, pointHeight >= 1,
      pointWidth <= 16384, pointHeight <= 16384
    else { throw RemoteError.invalidRecord }
    let scale: UInt8 = backingScale >= 1.5 ? 2 : 1
    let widthInPoints = UInt32(pointWidth.rounded())
    let heightInPoints = UInt32(pointHeight.rounded())
    return try DisplayRequest(
      width: widthInPoints * UInt32(scale), height: heightInPoints * UInt32(scale),
      scale: scale, refreshRate: UInt16(min(240, max(1, refreshRate))))
  }

  private static func displayRequest(for screen: NSScreen?) throws -> DisplayRequest {
    guard let screen else { throw RemoteError.invalidRecord }
    return try displayRequest(
      pointWidth: screen.frame.width, pointHeight: screen.frame.height,
      backingScale: screen.backingScaleFactor, refreshRate: screen.maximumFramesPerSecond)
  }

  private static func milliseconds(_ nanoseconds: UInt64) -> String {
    String(format: "%.1f ms", Double(nanoseconds) / 1_000_000)
  }

  private static var deviceName: String {
    Host.current().localizedName ?? ProcessInfo.processInfo.hostName
  }
}
