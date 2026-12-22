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
import Synchronization

struct DiscoveredPeer: Identifiable, Equatable {
  let name: String
  let address: String
  let interfaceName: String
  let key: Data
  let ready: Bool
  let proto: UInt16
  /// The peer is already in a session with another device.
  var busy = false
  var versionMatches: Bool { proto == protocolVersion }
  var canConnect: Bool { ready && !busy && versionMatches }
  /// A peer in another session can still be taken over: its session ends and this one starts.
  var canTakeOver: Bool { busy && versionMatches }

  var id: String { "\(key.base64EncodedString())-\(interfaceName)-\(address)" }
}

private struct PeerObservation {
  let peer: DiscoveredPeer
  let lastSeen: TimeInterval
}

private final class DisplayResultBox {
  private let result = Mutex<Result<SCDisplay, Error>?>(nil)

  func store(_ result: Result<SCDisplay, Error>) {
    self.result.withLock { $0 = result }
  }

  func load() -> Result<SCDisplay, Error>? {
    result.withLock { $0 }
  }
}

private struct QueuedInputEvent {
  let event: InputEvent
  let connectionID: ObjectIdentifier
  let generation: UInt64
}

private struct PeerRequestedDisconnect: LocalizedError {
  var reason = ""
  var errorDescription: String? {
    reason == ControlMessage.takeoverByeReason
      ? L10n.string("ほかの機器が接続したため切断されました")
      : L10n.string("相手が接続を閉じました")
  }
}

private final class ConnectionHeartbeat {
  private struct State {
    var tracker = HeartbeatTracker(clock: { DispatchTime.now().uptimeNanoseconds })
    var pingInFlight = false
  }

  private let state = Mutex(State())

  func start() {
    state.withLock { $0.tracker.start() }
  }
  func received() {
    state.withLock { $0.tracker.received() }
  }
  var timedOut: Bool {
    state.withLock { $0.tracker.isTimedOut() }
  }
  func beginPing() -> Bool {
    state.withLock { state in
      guard !state.pingInFlight else { return false }
      state.pingInFlight = true
      return true
    }
  }
  func finishPing() {
    state.withLock { $0.pingInFlight = false }
  }
}

private final class ResultBox<Value> {
  private let result = Mutex<Result<Value, Error>?>(nil)

  func store(_ result: Result<Value, Error>) {
    self.result.withLock { $0 = result }
  }

  func load() -> Result<Value, Error>? {
    result.withLock { $0 }
  }
}

private final class SecondaryCaptureState {
  private struct State {
    var selectionState: DisplaySelectionState
    var appliedSelection: DisplaySelection
    var sender: ScreenCaptureSender
    var compression: TileCompression
    var bitRateMbps: Int
    var maximumInFlight: Int
  }

  private let state: Mutex<State>

  init(selection: DisplaySelection, sender: ScreenCaptureSender, compression: TileCompression,
       bitRateMbps: Int, maximumInFlight: Int) {
    state = Mutex(
      State(
        selectionState: DisplaySelectionState(selection: selection),
        appliedSelection: selection,
        sender: sender,
        compression: compression,
        bitRateMbps: bitRateMbps,
        maximumInFlight: maximumInFlight))
  }

  func request(_ selection: DisplaySelection, list: DisplayList) -> UInt64 {
    state.withLock { state in
      _ = state.selectionState.choose(selection, from: list)
      return state.selectionState.revision
    }
  }

  func snapshot() -> (DisplaySelection?, UInt64) {
    state.withLock { ($0.selectionState.selection, $0.selectionState.revision) }
  }

  func accepts(_ revision: UInt64) -> Bool {
    state.withLock { $0.selectionState.accepts(revision: revision) }
  }

  func hasPendingSelection() -> Bool {
    state.withLock { $0.selectionState.selection != $0.appliedSelection }
  }

  func markApplied(_ selection: DisplaySelection) {
    state.withLock { $0.appliedSelection = selection }
  }

  func senderSnapshot() -> ScreenCaptureSender {
    state.withLock { $0.sender }
  }

  func setCompression(_ value: TileCompression, bitRateMbps: Int, maximumInFlight: Int) {
    state.withLock { state in
      state.compression = value
      state.bitRateMbps = bitRateMbps
      state.maximumInFlight = maximumInFlight
    }
  }

  func compressionSnapshot() -> TileCompression {
    state.withLock { $0.compression }
  }

  func bitRateSnapshot() -> Int {
    state.withLock { $0.bitRateMbps }
  }

  func maximumInFlightSnapshot() -> Int {
    state.withLock { $0.maximumInFlight }
  }

  func replaceSender(_ sender: ScreenCaptureSender) {
    state.withLock { $0.sender = sender }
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

  private struct State {
    var lastList: DisplayList
    var workItem: DispatchWorkItem?
    var registered = false
  }

  private let connection: RecordConnection
  private let isActive: () -> Bool
  private let makeList: () -> DisplayList?
  private let state: Mutex<State>

  init(
    connection: RecordConnection, initialList: DisplayList,
    isActive: @escaping () -> Bool, makeList: @escaping () -> DisplayList?
  ) {
    self.connection = connection
    state = Mutex(State(lastList: initialList))
    self.isActive = isActive
    self.makeList = makeList
  }

  func start() {
    let alreadyRegistered = state.withLock { state in
      defer { state.registered = true }
      return state.registered
    }
    guard !alreadyRegistered else { return }
    let context = Unmanaged.passUnretained(self).toOpaque()
    CGDisplayRegisterReconfigurationCallback(Self.callback, context)
  }

  func stop() {
    let shouldUnregister = state.withLock { state in
      defer {
        state.registered = false
        state.workItem?.cancel()
        state.workItem = nil
      }
      return state.registered
    }
    if shouldUnregister {
      CGDisplayRemoveReconfigurationCallback(
        Self.callback, Unmanaged.passUnretained(self).toOpaque())
    }
  }

  private func scheduleUpdate() {
    let item: DispatchWorkItem? = state.withLock { state in
      guard state.registered else { return nil }
      state.workItem?.cancel()
      let item = DispatchWorkItem { [weak self] in self?.sendUpdate() }
      state.workItem = item
      return item
    }
    guard let item else { return }
    DispatchQueue.global(qos: .utility).asyncAfter(
      deadline: .now() + .milliseconds(250), execute: item)
  }

  private func sendUpdate() {
    guard isActive(), let list = makeList() else { return }
    let changed = state.withLock { state in
      guard state.registered, list != state.lastList else { return false }
      state.lastList = list
      state.workItem = nil
      return true
    }
    guard changed else { return }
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
    interfaceName: NetworkInterfaceSelection.automaticName,
    compression: .automatic, maximumInFlight: 3,
    clipboardSharingEnabled: true)
  @Published private(set) var peers: [DiscoveredPeer] = []
  @Published private(set) var interfaceOptions: [NetworkInterfaceOption] = []
  @Published private(set) var explorationSecondsRemaining: Int?
  @Published private(set) var explorationMessage: String?
  @Published private(set) var status = L10n.string("停止中")
  @Published private(set) var connected = false
  @Published private(set) var connecting = false
  /// This Mac's role in the current or starting session; nil while idle.
  @Published private(set) var sessionRole: DeviceRole?
  /// What the listener for incoming connections is doing; `status` covers the outgoing side.
  @Published private(set) var acceptStatus = ""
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
  private let stateLock = Mutex(())
  private let approvalLock = Mutex(())
  private let peerLock = Mutex(())
  private let permissionLock = Mutex(())
  private let explorationLock = Mutex(())
  private let inputQueueLock = Mutex(())
  private let inputMetricsLock = Mutex(())
  private let pendingInputSequenceLock = Mutex(())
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
  /// Guarded by `stateLock`; one session at a time, in either role.
  private var activeSessionRole: DeviceRole?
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
  private var audioSharingSnapshot = true
  /// Secondary's audio tap for the current session. Guarded by `secondaryAudioLock`.
  private var secondaryAudio: SystemAudioStreamer?
  private let secondaryAudioLock = Mutex(())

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
    clipboardPasteboard: ClipboardPasteboard? = nil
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
      self.stateLock.withLock { _ in
        self.interfaceCandidateCache = candidates
        self.interfaceCandidateCacheUpdatedAt = DispatchTime.now().uptimeNanoseconds
      }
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
    stateLock.withLock { _ in
      return interfaceCandidateCache.first(where: { $0.name == interfaceName }).flatMap {
        NetworkInterfaceSelection.effectiveKind(for: $0)
      }
    }
  }

  func startExploration() {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in self?.startExploration() }
      return
    }
    let originalSelection = interfaceModeSnapshot().configuredName
    let started = explorationLock.withLock { _ in
      guard !explorationState.isActive,
        Self.canStartExploration(connected: connected, connecting: connecting)
      else { return false }
      explorationState.start(originalSelection: originalSelection)
      explorationPeersByInterface.removeAll()
      return true
    }
    guard started else { return }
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

  /// Called once a Secondary session is connected.
  func adoptSecondaryConnectionInterface(_ interfaceName: String) {
    let wasExploring = explorationLock.withLock { _ in explorationState.cancel() != nil }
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
    let originalSelection = explorationLock.withLock { _ in explorationState.cancel() }
    guard let originalSelection else { return }
    finishExploration(selectedInterfaceName: originalSelection, message: nil)
  }

  private func updateExplorationClock() {
    let update = explorationLock.withLock { _ in explorationState.update() }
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
    let recorded = explorationLock.withLock { _ in
      guard explorationState.isActive else { return false }
      explorationState.recordFound(interfaceName: interface.name, kind: kind)
      return true
    }
    guard recorded else { return }
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      guard self.explorationLock.withLock({ _ in self.explorationState.isActive }) else { return }
      self.explorationPeersByInterface[interface.name] = peer
      guard self.explorationSettleWorkItem == nil else { return }
      let item = DispatchWorkItem { [weak self] in self?.finishExplorationAfterDiscovery() }
      self.explorationSettleWorkItem = item
      DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: item)
    }
  }

  private func finishExplorationAfterDiscovery() {
    let selectedInterfaceName = explorationLock.withLock { _ in explorationState.finishFound() }
    guard let selectedInterfaceName else { return }
    if let peer = explorationPeersByInterface[selectedInterfaceName] {
      peers.removeAll { $0.key == peer.key }
      peers.append(peer)
    }
    finishExploration(selectedInterfaceName: selectedInterfaceName, message: nil)
  }

  private func finishExploration(selectedInterfaceName: String, message: String?) {
    explorationLock.withLock { _ in
      _ = explorationState.cancel()
    }
    explorationTimer?.setEventHandler {}
    explorationTimer?.cancel()
    explorationTimer = nil
    explorationSettleWorkItem?.cancel()
    explorationSettleWorkItem = nil
    explorationSecondsRemaining = nil
    explorationMessage = message
    explorationPeersByInterface.removeAll()
    settings.interfaceName = selectedInterfaceName
    stateLock.withLock { _ in
      configuredInterfaceName = selectedInterfaceName
    }
    onInterfaceSelection?(selectedInterfaceName)
    refreshInterfaceOptions()
    signalInterfaceModeChanged()
  }

  private func signalInterfaceModeChanged() {
    let semaphores = stateLock.withLock { _ in
      interfaceModeGeneration &+= 1
      let semaphores = [discoveryModeWakeSemaphore, acceptModeWakeSemaphore,
                        beaconModeWakeSemaphore].compactMap { $0 }
      return semaphores
    }
    semaphores.forEach { $0.signal() }
  }

  private func interfaceModeSnapshot() -> (generation: UInt64, exploring: Bool, configuredName: String) {
    let (generation, configuredName) = stateLock.withLock { _ in
      (interfaceModeGeneration, configuredInterfaceName)
    }
    let exploring = explorationLock.withLock { _ in explorationState.isActive }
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
    stateLock.withLock { _ in
      configuredInterfaceName = settings.interfaceName
      audioSharingSnapshot = settings.audioSharingEnabled
    }
    audioPlayer.setEnabled(settings.audioSharingEnabled)
    refreshInterfaceOptions()
    if IdentityStoreProvider.isTestHost && !allowsTestSessions {
      status = L10n.string("テストホストでは停止中")
      return
    }
    screenPermissionGranted = false
    let hasInputPostingPermission = inputPostingPermissionCheck()
    setInputPostingPermissionSnapshot(hasInputPostingPermission)
    inputPostingPermissionGranted = hasInputPostingPermission
    setPermissionSnapshot(false)
    let (run, stopSemaphore, discoveryModeWakeSemaphore, acceptModeWakeSemaphore, beaconModeWakeSemaphore) = stateLock.withLock { _ in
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
      return (run, stopSemaphore, discoveryModeWakeSemaphore, acceptModeWakeSemaphore, beaconModeWakeSemaphore)
    }
    status = L10n.string("接続先を検索中")
    acceptStatus = L10n.string("待ち受けの準備中")
    scheduleInputPostingPermissionRefresh(run: run)

    bootstrapQueue.async { [weak self] in
      guard let self else { return }
      do {
        let identity = try Self.loadIdentity(
          service: self.identityService, identityStore: self.identityStore)
        if let peers = try self.identityStore.load(service: self.peerService) {
          _ = try JSONDecoder().decode([PairedPeer].self, from: peers)
        }
        guard self.isRunActive(run) else { return }
        self.stateLock.withLock { _ in
          self.keychainReady = true
        }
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
        self.startSecondary(
          run: run, identity: identity, settings: settings, stopSemaphore: stopSemaphore,
          acceptModeWakeSemaphore: acceptModeWakeSemaphore,
          beaconModeWakeSemaphore: beaconModeWakeSemaphore)
      } catch {
        self.stateLock.withLock { _ in
          self.keychainReady = false
        }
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
    explorationLock.withLock { _ in
      _ = explorationState.cancel()
      explorationPeersByInterface.removeAll()
    }
    connecting = false
    let (listeners, discoveryListeners, sockets, sender, connection, wasMain, display, cancelCaptureWait, stopSemaphore, modeSemaphores) = stateLock.withLock { _ in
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
      let wasMain = activeSessionRole == .main
      activeSessionRole = nil
      secondaryClaimID = nil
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
      return (listeners, discoveryListeners, sockets, sender, connection, wasMain, display, cancelCaptureWait, stopSemaphore, modeSemaphores)
    }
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
    stopSecondaryAudio()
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
    peerLock.withLock { _ in
      peerNames.removeAll()
    }
    sessionRole = nil
    acceptStatus = ""
    status = L10n.string("停止中")
  }

  func requestScreenPermission() {
    screenPermissionGranted = CGRequestScreenCaptureAccess()
    setPermissionSnapshot(screenPermissionGranted)
    if screenPermissionGranted {
      status = connected ? L10n.format("接続中: %@", remoteName)
        : L10n.string("画面収録を許可済み。Secondary待機中")
      let sender = stateLock.withLock { _ in captureSender }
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
    permissionLock.withLock { _ in
      return inputPostingPermissionSnapshot
    }
  }

  private func setInputPostingPermissionSnapshot(_ value: Bool) {
    permissionLock.withLock { _ in
      inputPostingPermissionSnapshot = value
    }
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
    guard isRunActive(run), !hasInputPostingPermission,
      inputPostingPermissionTimer == nil
    else { return }
    let timer = DispatchSource.makeTimerSource(queue: .main)
    timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(100))
    timer.setEventHandler { [weak self] in
      guard let self else { return }
      guard self.inputPostingPermissionTimer === timer else { return }
      guard self.isRunActive(run) else {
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
            : L10n.string("接続先を検索中")
        }
        self.stopInputPostingPermissionRefresh()
      }
    }
    inputPostingPermissionTimer = timer
    timer.resume()
  }

  func sendInputEvent(_ event: InputEvent) {
    guard sessionRole == .main, connected, !displayTransitioning else { return }
    let (connection, run) = stateLock.withLock { _ in
      (recordConnection, activeRun)
    }
    guard let connection else { return }
    let connectionID = ObjectIdentifier(connection)
    let (generation, shouldSchedule) = inputQueueLock.withLock { _ in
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
      return (generation, shouldSchedule)
    }
    if shouldSchedule {
      scheduleInputDrain(connection: connection, run: run, generation: generation)
    }
  }

  /// A peer in another session that the user chose; the window asks before taking it over.
  @Published var pendingTakeover: DiscoveredPeer?

  /// Connects to the peer, or asks first when that ends the peer's current session.
  func requestConnection(to peer: DiscoveredPeer) {
    if peer.canConnect {
      connect(to: peer)
    } else if peer.canTakeOver {
      pendingTakeover = peer
    }
  }

  func resolveTakeover(_ confirmed: Bool) {
    guard let peer = pendingTakeover else { return }
    pendingTakeover = nil
    if confirmed { connect(to: peer, allowTakeover: true) }
  }

  /// Sends a registered key combination to the remote Mac as one press and release.
  func sendKeyShortcut(_ shortcut: KeyShortcut) {
    for event in shortcut.inputEvents(timestamp: DispatchTime.now().uptimeNanoseconds) {
      sendInputEvent(event)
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
    stateLock.withLock { _ in
      audioSharingSnapshot = enabled
    }
    audioPlayer.setEnabled(enabled)
    guard sessionRole == .main, connected else { return }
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
    guard sessionRole != .secondary,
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
    stateLock.withLock { _ in
      guard isActive, activeRun == run, recordConnection === connection else { return nil }
      return socketTransport
    }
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
      enum DrainStep {
        case superseded(hasPending: Bool)
        case empty
        case send(QueuedInputEvent)
      }
      let step: DrainStep = inputQueueLock.withLock { _ in
        guard inputQueueGeneration == generation else {
          inputDrainScheduled = false
          return .superseded(hasPending: !inputQueue.isEmpty)
        }
        guard let next = inputQueue.first else {
          inputDrainScheduled = false
          return .empty
        }
        inputQueue.removeFirst()
        return .send(next)
      }
      let next: QueuedInputEvent
      switch step {
      case .empty:
        return
      case .send(let event):
        next = event
      case .superseded(let hasPending):
        let current = currentConnection()
        if hasPending, let nextConnection = current.0 {
          let (nextGeneration, shouldReschedule) = inputQueueLock.withLock { _ in
            let nextGeneration = inputQueueGeneration
            let shouldReschedule = !inputDrainScheduled && !inputQueue.isEmpty
            if shouldReschedule { inputDrainScheduled = true }
            return (nextGeneration, shouldReschedule)
          }
          if shouldReschedule {
            scheduleInputDrain(
              connection: nextConnection, run: current.1, generation: nextGeneration)
          }
        }
        return
      }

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
          inputMetricsLock.withLock { _ in
            inputLatencyLedger.recordSent(
              sequence: sequence, at: DispatchTime.now().uptimeNanoseconds)
          }
          try connection.send(.control, ControlMessage.inputSequence(sequence).encoded)
        }
        try connection.send(.input, next.event.encoded)
      } catch {
        if let failedSequence = queuedSequence {
          inputMetricsLock.withLock { _ in
            inputLatencyLedger.cancel(sequence: failedSequence)
          }
        }
        resetInputQueue(ifGeneration: generation)
        let socket = stateLock.withLock { _ in recordConnection === connection ? socketTransport : nil }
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
    inputQueueLock.withLock { _ in
      if generation == nil || inputQueueGeneration == generation {
        inputQueueGeneration &+= 1
        inputQueue.removeAll()
        inputDrainScheduled = false
      }
    }
  }

  private func currentConnection() -> (RecordConnection?, Int) {
    stateLock.withLock { _ in
      return (recordConnection, activeRun)
    }
  }

  func selectDisplay(_ selection: DisplaySelection) {
    guard sessionRole == .main, connected,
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
    // Kept for the next session as Main; a Secondary session follows the Main's settings.
    var updated = settings
    updated.compression = requested
    updated.hevcBitrateMbps = [0, 20, 50, 100].contains(bitRateMbps) ? bitRateMbps : 0
    if let maximumInFlight { updated.maximumInFlight = min(3, max(1, maximumInFlight)) }
    settings = updated
    guard sessionRole == .main else { return }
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
    // The last physical screen is kept even after the virtual display was chosen.
    guard let name = defaults.string(forKey: "lastDisplayName"),
      let width = defaults.object(forKey: "lastDisplayWidth") as? UInt32,
      let height = defaults.object(forKey: "lastDisplayHeight") as? UInt32
    else { return nil }
    return .physical(name: name, pixelWidth: width, pixelHeight: height)
  }

  /// Starts a session with the peer. When the peer is in another session, it is taken over
  /// only with `allowTakeover`, after the user has confirmed.
  func connect(to peer: DiscoveredPeer, allowTakeover: Bool = false) {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in
        self?.connect(to: peer, allowTakeover: allowTakeover)
      }
      return
    }
    let (isKeychainReady, attemptGeneration) = stateLock.withLock { _ in
      (keychainReady, connectGeneration)
    }
    let takeover = !peer.canConnect && allowTakeover && peer.canTakeOver
    guard isKeychainReady, !connecting, !connected, peer.canConnect || takeover else { return }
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
    guard claimMainSession() else {
      status = L10n.string("ほかの Mac から接続されているため接続できません")
      return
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
      releaseMainSession()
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
        if takeover {
          // Asks the Secondary to end its current session before this one starts.
          try result.0.send(.control, ControlMessage.takeover.encoded)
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

  func disconnect(reason: String = "user") {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in self?.disconnect(reason: reason) }
      return
    }
    let closing: (SocketTransport?, RecordConnection?, [SocketTransport])? = stateLock.withLock { _ in
      let socket = socketTransport
      var sockets = Array(activeSockets.values)
      if let socket, !sockets.contains(where: { $0 === socket }) { sockets.append(socket) }
      guard socket != nil || connecting || !sockets.isEmpty else { return nil }
      connectGeneration &+= 1
      for activeSocket in sockets {
        intentionalSockets.insert(ObjectIdentifier(activeSocket))
      }
      return (socket, recordConnection, sockets)
    }
    guard let (socket, connection, sockets) = closing else { return }

    cancelApproval()
    if let socket, let connection {
      sendQueue.async {
        try? connection.send(.control, ControlMessage.bye(reason).encoded)
        socket.close()
      }
      for activeSocket in sockets where activeSocket !== socket { activeSocket.close() }
    } else {
      sockets.forEach { $0.close() }
      stateLock.withLock { _ in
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
      }
      inputReplayer.suspend(timestamp: DispatchTime.now().uptimeNanoseconds)
      returnToPeerList(error: nil, userInitiated: true)
    }
  }

  private static func isPeerRequestedDisconnect(_ error: Error) -> Bool {
    error is PeerRequestedDisconnect || (error as? RemoteError) == .peerRequestedDisconnect
  }

  func resolveApproval(_ approved: Bool) {
    let resolved: (DispatchSemaphore, UUID?)? = approvalLock.withLock { _ in
      guard let semaphore = approvalSemaphore else { return nil }
      approvalResult = approved
      approvalSemaphore = nil
      return (semaphore, approvalID)
    }
    guard let (semaphore, resolvedID) = resolved else { return }
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      let isCurrent = self.approvalLock.withLock { _ in self.approvalID == resolvedID }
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
      key: key, ready: beacon.ready, proto: beacon.proto, busy: beacon.isBusy)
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
      return L10n.format("%@で待ち受け中", label)
    }
    guard showUSBWarning, !sorted.contains(where: { $0.name == "bridge0" }) else {
      return L10n.format("%@で待ち受け中", label)
    }
    return L10n.format("%@で待ち受け中。USB 接続のため速度が落ちることがあります", label)
  }
  private func currentInterfaceCandidates() -> [LinkInterface] {
    stateLock.withLock { _ in
      return activeInterfaceCandidates
    }
  }

  func activeInterfaceCandidatesSnapshot() -> [LinkInterface] {
    currentInterfaceCandidates()
  }

  private func resolvedInterfaceCandidates() -> [NetworkInterfaceCandidate] {
    interfaceInventoryQueue.sync {
      let (cached, updatedAt) = stateLock.withLock { _ in
        (interfaceCandidateCache, interfaceCandidateCacheUpdatedAt)
      }
      let now = DispatchTime.now().uptimeNanoseconds
      if !cached.isEmpty, now >= updatedAt, now - updatedAt < 1_000_000_000 {
        return cached
      }
      let candidates = interfaceCandidateResolver()
      stateLock.withLock { _ in
        interfaceCandidateCache = candidates
        interfaceCandidateCacheUpdatedAt = now
      }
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
    stateLock.withLock { _ in
      guard isActive, activeRun == run else { return }
      activeInterfaceCandidates = candidates
    }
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
            let installed = self.stateLock.withLock { _ in
              guard self.isActive && self.activeRun == run else { return false }
              self.beaconListeners = [created]
              return true
            }
            guard installed else {
              created.close()
              return
            }
            listener = created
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
              } else {
                let interfaceLabels = interfaces.map { interface in
                  interface.kind.map { "\(interface.name) — \($0.title)" } ?? interface.name
                }
                self.publishStatusUnlessConnected(
                  L10n.format("接続先を検索中（%@）", interfaceLabels.joined(separator: ", ")),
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
          if self.interfaceModeSnapshot().exploring,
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
            guard let key = Data(base64Encoded: beacon.key) else { continue }
            self.peerLock.withLock { _ in
              self.peerNames[key] = beacon.name
            }
            if let peer = Self.discoveredSecondary(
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
          self.stateLock.withLock { _ in
            if self.activeRun == run { self.beaconListeners.removeAll() }
          }
          self.publishStatusUnlessConnected(L10n.format("検索中: %@", error.localizedDescription), run: run)
          _ = stopSemaphore.wait(timeout: .now() + 0.5)
        }
      }
      listener?.close()
      self.stateLock.withLock { _ in
        if self.activeRun == run { self.beaconListeners.removeAll() }
      }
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
      var advertisers: [String: BonjourAdvertiser] = [:]
      defer {
        listeners.values.forEach { $0.close() }
        advertisers.values.forEach { $0.stop() }
        self.stateLock.withLock { _ in
          if self.activeRun == run { self.tcpListeners = [] }
        }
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
            var interfaces: [LinkInterface] = []
            var cableError: Error?
            do {
              interfaces = try self.interfacesForCurrentMode(configuredName: mode.configuredName)
            } catch {
              cableError = error
            }
            let mobileInterfaces = settings.mobileAccessEnabled && !mode.exploring
              ? self.mobileAccessInterfaces() : []
            let listeningNames = Set(interfaces.map(\.name))
            interfaces += mobileInterfaces.map(\.interface)
              .filter { !listeningNames.contains($0.name) }
            self.updateBonjourAdvertisers(
              &advertisers, for: mobileInterfaces, identity: identity)
            if interfaces.isEmpty, let cableError { throw cableError }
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
            let installed = self.stateLock.withLock { _ in
              guard self.isActive, self.activeRun == run else { return false }
              self.tcpListeners = Array(listeners.values)
              return true
            }
            guard installed else {
              listeners.values.forEach { $0.close() }
              return
            }
            let openedInterfaces = interfaces.filter { listeners[$0.name] != nil }
            let failures = listenerErrors.sorted { $0.key < $1.key }
              .map { "\($0.key): \($0.value)" }.joined(separator: ", ")
            if listeners.isEmpty {
              let message = failures.isEmpty
                ? Self.noInterfaceMessage(mode.configuredName)
                : L10n.format("待ち受けエラー: %@", failures)
              self.publishAcceptStatus(message, run: run)
              _ = acceptModeWakeSemaphore.wait(timeout: .now() + 0.5)
              continue
            }
            let waitingStatus = Self.waitingInterfaceStatus(
              openedInterfaces,
              showUSBWarning: mode.configuredName.lowercased()
                == NetworkInterfaceSelection.automaticName)
            self.publishAcceptStatus(
              failures.isEmpty ? waitingStatus
                : L10n.format("%@。待ち受けエラー: %@", waitingStatus, failures),
              run: run)
          } catch {
            listeners.values.forEach { $0.close() }
            listeners.removeAll()
            listenerErrors.removeAll()
            listenerSignatures.removeAll()
            advertisers.values.forEach { $0.stop() }
            advertisers.removeAll()
            self.stateLock.withLock { _ in
              if self.activeRun == run { self.tcpListeners = [] }
            }
            self.publishAcceptStatus(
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
              // Busy: a paired device may still ask to take the session over.
              self.connectionQueue.async { [weak self] in
                guard let self else {
                  socket.close()
                  return
                }
                self.handleTakeoverRequest(
                  socket: socket, identity: identity, run: run, settings: settings,
                  interfaceName: interfaceName)
              }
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
            self.publishAcceptStatus(
              L10n.format("接続待機中 (%@): %@", interfaceName, error.localizedDescription), run: run)
            listener.close()
            listeners.removeValue(forKey: interfaceName)
            listenerSignatures.removeValue(forKey: interfaceName)
            listenerErrors[interfaceName] = error.localizedDescription
            self.stateLock.withLock { _ in
              if self.activeRun == run { self.tcpListeners = Array(listeners.values) }
            }
            _ = stopSemaphore.wait(timeout: .now() + 0.5)
            guard self.isRunActive(run) else { return }
            nextInterfaceRefresh = ProcessInfo.processInfo.systemUptime + 0.5
            break
          }
        }
      }
    }
  }
  /// LAN links where iPhone and iPad connect.
  private func mobileAccessInterfaces() -> [(interface: LinkInterface, address: String)] {
    NetworkInterfaceSelection.mobileAccessInterfaces(from: interfaceCandidateResolver())
      .map { entry in
        (LinkInterface(
          name: entry.candidate.name, preferredIPv4Address: entry.address,
          kind: NetworkInterfaceSelection.effectiveKind(for: entry.candidate)),
         entry.address)
      }
  }

  /// Advertises this Secondary over Bonjour on each LAN link and withdraws it from the rest.
  private func updateBonjourAdvertisers(
    _ advertisers: inout [String: BonjourAdvertiser],
    for interfaces: [(interface: LinkInterface, address: String)],
    identity: HandshakeIdentity
  ) {
    let names = Set(interfaces.map(\.interface.name))
    for name in advertisers.keys where !names.contains(name) {
      advertisers.removeValue(forKey: name)?.stop()
    }
    // Index 0 would advertise on every interface, including cable links.
    for (interface, address) in interfaces where interface.index != 0 {
      let advertiser = advertisers[interface.name] ?? BonjourAdvertiser()
      advertisers[interface.name] = advertiser
      let busy = isInSession
      let record = BonjourPeerRecord(
        name: String(Self.deviceName.prefix(64)), key: identity.publicKey,
        ready: hasScreenPermission && !busy, address: address, busy: busy)
      do {
        try advertiser.publish(
          serviceName: String(Self.deviceName.prefix(63)), interfaceIndex: interface.index,
          port: tcpPort, record: record)
      } catch {
        videoLogger.error(
          "bonjour publish failed interface=\(interface.name, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
      }
    }
  }

  /// Handles a connection that arrived while this Mac was in a session. Only a device that is
  /// already paired, and that asks with `takeover` right after pairing, ends the current session
  /// and takes its place; any other connection is closed.
  private func handleTakeoverRequest(
    socket: SocketTransport, identity: HandshakeIdentity, run: Int, settings: SessionSettings,
    interfaceName: String
  ) {
    // Pairing and the request must finish quickly; a silent peer must not hold the socket.
    let deadline = DispatchWorkItem { socket.close() }
    DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: deadline)
    do {
      var peerKey: Data?
      let name = socket.remoteAddress ?? "Main"
      let result = try Pairing.authenticate(
        socket: socket,
        identity: identity,
        role: "secondary",
        approve: { _ in false },
        peerNameForKey: { [weak self] key in self?.remotePeerName(for: key) ?? name },
        service: peerService,
        identityStore: identityStore,
        onAuthenticatedPeerKey: { peerKey = $0 })
      let (channel, payload) = try result.0.receive()
      guard channel == .control, case .takeover = try ControlMessage.decode(payload) else {
        throw RemoteError.invalidRecord
      }
      deadline.cancel()
      videoLogger.info("takeover requested; ending the current session")
      disconnect(reason: ControlMessage.takeoverByeReason)
      let claimID = UUID()
      let giveUp = ProcessInfo.processInfo.systemUptime + 5
      while !claimSecondaryConnection(claimID, run: run) {
        guard isRunActive(run), ProcessInfo.processInfo.systemUptime < giveUp else {
          throw RemoteError.invalidRecord
        }
        usleep(50_000)
      }
      guard trackSocket(socket, run: run) else {
        releaseSecondaryClaim(claimID)
        socket.close()
        return
      }
      handleSecondary(
        socket: socket, identity: identity, run: run, settings: settings, claimID: claimID,
        interfaceName: interfaceName, authenticated: (result.0, peerKey))
    } catch {
      deadline.cancel()
      videoLogger.info(
        "takeover refused error=\(error.localizedDescription, privacy: .public)")
      socket.close()
    }
  }

  private func handleSecondary(
    socket: SocketTransport, identity: HandshakeIdentity, run: Int, settings: SessionSettings,
    claimID: UUID, interfaceName: String,
    authenticated: (connection: RecordConnection, peerKey: Data?)? = nil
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
      stopSecondaryAudio()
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
      let connection: RecordConnection
      if let authenticated {
        connection = authenticated.connection
        authenticatedMainKey = authenticated.peerKey
      } else {
        connection = try Pairing.authenticate(
          socket: socket,
          identity: identity,
          role: "secondary",
          approve: { [weak self] sas in self?.requestApproval(sas, socket: socket) ?? false },
          peerNameForKey: { [weak self] key in self?.remotePeerName(for: key) ?? name },
          service: peerService,
          identityStore: identityStore,
          onAuthenticatedPeerKey: { authenticatedMainKey = $0 }).0
      }
      stateLock.withLock { _ in
        connectedMainKey = authenticatedMainKey
      }
      guard isRunActive(run) else {
        socket.close()
        untrackSocket(socket)
        return
      }
      var (requestChannel, requestPayload) = try connection.receive()
      // A Main that saw this Mac busy asks to take over; the session has already ended.
      if requestChannel == .control, case .takeover? = try? ControlMessage.decode(requestPayload) {
        (requestChannel, requestPayload) = try connection.receive()
      }
      guard requestChannel == .control,
        case .displayRequest(let request) = try ControlMessage.decode(requestPayload)
      else { throw RemoteError.invalidRecord }
      let initialList = try currentDisplayList()
      stateLock.withLock { _ in
        logicalMainDisplayID = initialList.displays.first(where: \.isMain)?.id
      }
      try connection.send(.control, ControlMessage.displayList(initialList).encoded)
      let displayMonitor = DisplayReconfigurationMonitor(
        connection: connection, initialList: initialList,
        isActive: { [weak self] in self?.isRunActive(run) ?? false },
        makeList: { [weak self] in try? self?.currentDisplayList() })
      displayMonitor.start()
      defer { displayMonitor.stop() }
      let setup = try DisplayNegotiation.receiveSetup(over: connection)
      var sessionSettings = settings
      sessionSettings.compression = setup.videoSettings.compression
      sessionSettings.hevcBitrateMbps = Int(setup.videoSettings.bitRateMbps)
      sessionSettings.maximumInFlight = Int(setup.videoSettings.maximumInFlight)
      sessionSettings.audioSharingEnabled = setup.audioEnabled
      // A session starts on an existing screen even when an older Main asks for the virtual
      // display: adding and removing displays can stall WindowServer. The virtual display is made
      // only when the Main picks it during the session.
      let requestedSelection = setup.selection == .virtual
        ? DisplaySelectionResolver.initial(from: initialList, previous: nil) : setup.selection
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
          try connection.send(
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
          try connection.send(.control, ControlMessage.notice("選択した画面が見つからないためメイン画面に切り替えました").encoded)
        }
      }
      if !hasScreenPermission {
        try connection.send(.control, ControlMessage.notice("画面収録の許可が必要です").encoded)
      }
      if !hasInputPostingPermission {
        try connection.send(
          .control, ControlMessage.notice("キーとマウスの操作の許可が必要です").encoded)
      }
      guard isRunActive(run) else { throw VirtualDisplayError.cancelled }
      configureInputReplayer(
        display: requestedDisplay, pixelSize: requestedPixelSize)
      let createdSender = makeSecondarySender(
        connection: connection, socket: socket, settings: sessionSettings, run: run,
        requestedDisplay: requestedDisplay, requestedDisplayScale: UInt32(request.scale),
        requestedPixelSize: requestedPixelSize)
      guard installConnection(connection, socket: socket, sender: createdSender, run: run) else {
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
        maximumInFlight: sessionSettings.maximumInFlight)
      activeCaptureState = captureState
      if sessionSettings.audioSharingEnabled {
        startSecondaryAudio(connection: connection, run: run)
      }
      preserveVirtualDisplay = receiveSecondary(
        connection: connection, socket: socket, captureState: captureState, request: request,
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
    initialFrameNumber: UInt32 = 0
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
      onBeforeVideoFrame: { [weak self] captureTime in
        guard let self else { return }
        let sequences = self.pendingInputSequenceLock.withLock { _ in
          let count = self.pendingSecondaryInputSequences.prefix {
            $0.replayedAt <= captureTime
          }.count
          let sequences = Array(self.pendingSecondaryInputSequences.prefix(count))
          self.pendingSecondaryInputSequences.removeFirst(count)
          return sequences
        }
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

  /// Takes the single session slot for an incoming connection; fails while this Mac is
  /// already Main or Secondary in another session.
  private func claimSecondaryConnection(_ id: UUID, run: Int) -> Bool {
    let claimed = stateLock.withLock { _ in
      guard isActive, activeRun == run, secondaryClaimID == nil, activeSessionRole == nil
      else { return false }
      secondaryClaimID = id
      activeSessionRole = .secondary
      return true
    }
    if claimed { publishSessionRole() }
    return claimed
  }

  private func releaseSecondaryClaim(_ id: UUID) {
    let released = stateLock.withLock { _ in
      guard secondaryClaimID == id else { return false }
      secondaryClaimID = nil
      if activeSessionRole == .secondary { activeSessionRole = nil }
      return true
    }
    if released { publishSessionRole() }
  }

  /// Takes the session slot for an outgoing connection. Main thread only.
  private func claimMainSession() -> Bool {
    let claimed = stateLock.withLock { _ in
      // A leftover Main claim is stale here: the caller checked it is not connecting or connected.
      guard secondaryClaimID == nil, activeSessionRole != .secondary else { return false }
      activeSessionRole = .main
      return true
    }
    sessionRole = sessionRoleSnapshot
    return claimed
  }

  /// Main thread only.
  private func releaseMainSession() {
    stateLock.withLock { _ in
      if activeSessionRole == .main { activeSessionRole = nil }
    }
    sessionRole = sessionRoleSnapshot
  }

  var sessionRoleSnapshot: DeviceRole? {
    stateLock.withLock { _ in activeSessionRole }
  }

  private var isInSession: Bool { sessionRoleSnapshot != nil }

  private func publishSessionRole() {
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.sessionRole = self.sessionRoleSnapshot
    }
  }

  private func publishAcceptStatus(_ value: String, run: Int) {
    DispatchQueue.main.async { [weak self] in
      guard let self, self.isRunActive(run) else { return }
      self.acceptStatus = value
    }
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
          // With no cable, a Secondary open to iPhone and iPad still listens on the LAN; the
          // accept loop reports that instead.
          if !settings.mobileAccessEnabled {
            publishAcceptStatus(
              Self.interfaceErrorMessage(mode.configuredName, error: error), run: run)
          }
        }
      }
      if !interfaces.isEmpty {
        do {
        let busy = isInSession
        let beacon = Beacon(
          role: "secondary", name: Self.deviceName, key: identity.publicKey,
          ready: hasScreenPermission && !busy, busy: busy)
        let data = try JSONEncoder().encode(beacon)
        for interface in interfaces {
          do {
            try beaconBroadcaster(data, interface, beaconPort, beaconDestinationAddress)
          } catch {
            publishAcceptStatus(
              L10n.format("ビーコン送信エラー (%@): %@", interface.name, error.localizedDescription), run: run)
          }
        }
        } catch {
          publishAcceptStatus(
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
    // Main may ask for a new virtual display size mid-session, for example when an iPad window
    // is resized.
    var currentRequest = request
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
            pendingInputSequenceLock.withLock { _ in
              if let sequence = pendingSecondaryInputSequence {
                if hasInputPostingPermission {
                  if pendingSecondaryInputSequences.count >= 128 {
                    pendingSecondaryInputSequences.removeFirst()
                  }
                  pendingSecondaryInputSequences.append((sequence, DispatchTime.now().uptimeNanoseconds))
                }
                pendingSecondaryInputSequence = nil
              }
            }
          }
          continue
        }
        guard channel == .control else { throw RemoteError.invalidRecord }
        switch try ControlMessage.decode(payload) {
        case .inputSequence(let sequence):
          pendingInputSequenceLock.withLock { _ in
            pendingSecondaryInputSequence = sequence
          }
        case .ping(let value):
          try connection.send(.control, ControlMessage.pong(value).encoded)
        case .pong:
          break
        case .frameAck(let frame):
          captureState.acknowledge(frame)
          case .setCompression(let compression, let bitRateMbps, let maximumInFlight):
            guard compression != .automatic else {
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
            let updatedSettings = draftSettings
            let activeRequest = currentRequest
            if captureState.hasPendingSelection() {
              displayQueue.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
                guard let self, captureState.accepts(revision), self.isRunActive(run) else { return }
                self.reconfigureSecondary(
                  requested: currentSelection, revision: revision, captureState: captureState,
                  request: activeRequest, list: list, connection: connection, socket: socket,
                  settings: updatedSettings, run: run)
              }
            } else {
              displayQueue.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
                guard let self, captureState.accepts(revision), self.isRunActive(run) else { return }
                self.reconfigureSecondaryVideo(
                  revision: revision, captureState: captureState, request: activeRequest,
                  connection: connection, socket: socket, settings: updatedSettings, run: run)
              }
            }
          case .requestKeyframe:
            captureState.senderSnapshot().requestKeyframe()
          case .setAudioEnabled(let enabled):
            if enabled {
              startSecondaryAudio(connection: connection, run: run)
            } else {
              stopSecondaryAudio()
            }
        case .bye(let reason):
          throw PeerRequestedDisconnect(reason: reason)
        case .selectDisplay(let requested):
          scheduleSecondaryReconfiguration(
            requested, captureState: captureState, request: currentRequest,
            initialList: initialList, connection: connection, socket: socket,
            settings: settings, run: run)
        case .displayRequest(let newRequest):
          guard newRequest != currentRequest else { break }
          currentRequest = newRequest
          // Only the virtual display follows Main's size; a physical display keeps its own.
          guard captureState.snapshot().0 == .virtual else { break }
          scheduleSecondaryReconfiguration(
            .virtual, captureState: captureState, request: newRequest,
            initialList: initialList, connection: connection, socket: socket,
            settings: settings, run: run)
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
      stopSecondaryAudio()
      publishDisconnected(error: error, run: run, socket: socket)
      return unexpected
    }
    return false
  }

  private func scheduleSecondaryReconfiguration(
    _ requested: DisplaySelection, captureState: SecondaryCaptureState, request: DisplayRequest,
    initialList: DisplayList, connection: RecordConnection, socket: SocketTransport,
    settings: SessionSettings, run: Int
  ) {
    let latestList = (try? currentDisplayList()) ?? initialList
    let revision = captureState.request(requested, list: latestList)
    var updatedSettings = settings
    updatedSettings.compression = captureState.compressionSnapshot()
    updatedSettings.hevcBitrateMbps = captureState.bitRateSnapshot()
    updatedSettings.maximumInFlight = captureState.maximumInFlightSnapshot()
    displayQueue.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
      guard let self, captureState.accepts(revision), self.isRunActive(run) else { return }
      self.reconfigureSecondary(
        requested: captureState.snapshot().0 ?? requested, revision: revision,
        captureState: captureState, request: request, list: latestList,
        connection: connection, socket: socket, settings: updatedSettings, run: run)
    }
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
      requestedPixelSize: pixelSize, initialFrameNumber: nextFrameNumber)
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
    guard captureState.accepts(revision), isRunActive(run), isInstalledSocket(socket) else { return }
    let sender = makeSecondarySender(
      connection: connection, socket: socket, settings: settings, run: run,
      requestedDisplay: display,
      requestedDisplayScale: pixelSize == nil ? nil : UInt32(request.scale),
      requestedPixelSize: pixelSize, initialFrameNumber: nextFrame)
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
            inputMetricsLock.withLock { _ in
              _ = inputLatencyLedger.recordApplied(sequence: sequence)
            }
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
          case .bye(let reason):
            throw PeerRequestedDisconnect(reason: reason)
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

  /// Starts sending Secondary's audio to Main for this session, replacing any earlier tap.
  private func startSecondaryAudio(connection: RecordConnection, run: Int) {
    guard isRunActive(run) else { return }
    let streamer = SystemAudioStreamer(connection: connection)
    let previous = secondaryAudioLock.withLock { _ in
      let previous = secondaryAudio
      secondaryAudio = streamer
      return previous
    }
    previous?.stop()
    do {
      try streamer.start()
    } catch {
      Logger(subsystem: "com.mtkg.macRemote", category: "audio").error(
        "audio tap failed: \(String(describing: error), privacy: .public)")
      secondaryAudioLock.withLock { _ in
        if secondaryAudio === streamer { secondaryAudio = nil }
      }
    }
    // A session that ended while the tap was starting must not leave it running.
    if !isRunActive(run) { stopSecondaryAudio() }
  }

  private func stopSecondaryAudio() {
    let streamer = secondaryAudioLock.withLock { _ in
      let streamer = secondaryAudio
      secondaryAudio = nil
      return streamer
    }
    streamer?.stop()
  }

  private var isAudioSharingEnabledSnapshot: Bool {
    stateLock.withLock { _ in
      return audioSharingSnapshot
    }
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
    let (ownVirtualID, previousMainID) = stateLock.withLock { _ in
      (virtualDisplayRun == activeRun ? virtualDisplay?.displayID : nil, logicalMainDisplayID)
    }
    let physicalIDs = ids.prefix(Int(count)).filter { $0 != ownVirtualID }
    let activeMainID = CGMainDisplayID()
    let preferredMainID = ownVirtualID == activeMainID ? previousMainID : activeMainID
    let mainID =
      physicalIDs.contains(where: { $0 == preferredMainID })
      ? preferredMainID : physicalIDs.first
    if ownVirtualID == nil, let mainID {
      stateLock.withLock { _ in
        logicalMainDisplayID = mainID
      }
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
      let (latencyValues, median, p95) = self.inputMetricsLock.withLock { _ in
        let latencyValues = self.inputLatencyLedger.recordDisplay(
          at: DispatchTime.now().uptimeNanoseconds)
        let median = self.inputLatencyLedger.median
        let p95 = self.inputLatencyLedger.p95
        return (latencyValues, median, p95)
      }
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
    let registered = approvalLock.withLock { _ in
      guard approvalSemaphore == nil else { return false }
      approvalResult = false
      approvalSemaphore = semaphore
      approvalID = identifier
      return true
    }
    guard registered else { return false }
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      let isCurrent = self.approvalLock.withLock { _ in self.approvalID == identifier }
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
    let approved = approvalLock.withLock { _ in
      let approved = didSignal && approvalID == identifier && approvalResult
      if approvalID == identifier {
        approvalSemaphore = nil
        approvalID = nil
      }
      return approved
    }
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      let isCurrent = self.approvalLock.withLock { _ in self.approvalID == nil }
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
    peerLock.withLock { _ in
      guard let key else { return nil }
      return peerNames[key]
    }
  }

  private var hasScreenPermission: Bool {
    permissionLock.withLock { _ in
      return permissionSnapshot
    }
  }

  private func setPermissionSnapshot(_ value: Bool) {
    permissionLock.withLock { _ in
      permissionSnapshot = value
    }
  }

  private func installIdentity(_ identity: HandshakeIdentity) {
    stateLock.withLock { _ in
      self.identity = identity
    }
  }

  private func currentIdentity(run: Int) throws -> HandshakeIdentity {
    try stateLock.withLock { _ in
      guard isActive, activeRun == run, let identity else { throw RemoteError.authenticationFailed }
      return identity
    }
  }

  private func installConnection(
    _ connection: RecordConnection, socket: SocketTransport, sender: ScreenCaptureSender?, run: Int,
    expectedConnectGeneration: UInt64? = nil, requireInstalledSocket: Bool = false
  ) -> Bool {
    let installed = stateLock.withLock { _ in
      guard isActive, activeRun == run,
        expectedConnectGeneration == nil || connectGeneration == expectedConnectGeneration,
        !requireInstalledSocket || socketTransport === socket
      else { return false }
      recordConnection = connection
      socketTransport = socket
      captureSender = sender
      return true
    }
    if !installed { socket.close() }
    return installed
  }

  private func installVirtualDisplay(
    _ display: VirtualDisplay, run: Int, ownerKey: Data? = nil, request: DisplayRequest,
    socket: SocketTransport? = nil
  ) -> Bool {
    stateLock.withLock { _ in
      guard isActive, activeRun == run, virtualDisplay == nil,
        socket == nil || socketTransport === socket else {
        return false
      }
      virtualDisplay = display
      virtualDisplayRun = run
      virtualDisplayOwnerKey = ownerKey ?? connectedMainKey
      virtualDisplayRequest = request
      virtualDisplayGrace = nil
      return true
    }
  }

  private func clearVirtualDisplay(run: Int) {
    stateLock.withLock { _ in
      if virtualDisplayRun == run {
        virtualDisplay = nil
        virtualDisplayRun = nil
        virtualDisplayOwnerKey = nil
        virtualDisplayRequest = nil
        virtualDisplayGrace = nil
      }
    }
  }

  private func discardVirtualDisplay(_ display: VirtualDisplay, run: Int) {
    stateLock.withLock { _ in
      if virtualDisplay === display, virtualDisplayRun == run {
        virtualDisplay = nil
        virtualDisplayRun = nil
        virtualDisplayOwnerKey = nil
        virtualDisplayRequest = nil
        virtualDisplayGrace = nil
      }
    }
    display.destroy()
  }

  private func takeVirtualDisplay(run: Int) -> VirtualDisplay? {
    stateLock.withLock { _ in
      guard virtualDisplayRun == run else { return nil }
      let display = virtualDisplay
      virtualDisplay = nil
      virtualDisplayRun = nil
      virtualDisplayOwnerKey = nil
      virtualDisplayRequest = nil
      virtualDisplayGrace = nil
      return display
    }
  }

  private func currentVirtualDisplay(run: Int) -> VirtualDisplay? {
    stateLock.withLock { _ in
      guard virtualDisplayRun == run else { return nil }
      return virtualDisplay
    }
  }

  private func ownsVirtualDisplay(ownerKey: Data, run: Int) -> Bool {
    stateLock.withLock { _ in
      return virtualDisplayRun == run && virtualDisplayOwnerKey == ownerKey
    }
  }

  private func takeReusableVirtualDisplay(
    ownerKey: Data, request: DisplayRequest, run: Int
  ) -> VirtualDisplay? {
    stateLock.withLock { _ in
      guard isActive, activeRun == run, virtualDisplayRun == run,
        let grace = virtualDisplayGrace,
        grace.permitsReuse(
          by: ownerKey, request: request, at: DispatchTime.now().uptimeNanoseconds)
      else { return nil }
      virtualDisplayGrace = nil
      return virtualDisplay
    }
  }

  private func scheduleVirtualDisplayExpiry(display: VirtualDisplay, run: Int) {
    let scheduled: VirtualDisplayGrace? = stateLock.withLock { _ in
      let disconnectedAt = DispatchTime.now().uptimeNanoseconds
      guard let ownerKey = virtualDisplayOwnerKey, let request = virtualDisplayRequest,
        virtualDisplay === display, virtualDisplayRun == run
      else { return nil }
      let grace = VirtualDisplayGrace(
        ownerKey: ownerKey, request: request, disconnectedAtNanoseconds: disconnectedAt)
      virtualDisplayGrace = grace
      return grace
    }
    guard let grace = scheduled else { return }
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
      enum Expiry { case superseded, notYet, expired }
      let expiry: Expiry = self.stateLock.withLock { _ in
        guard self.virtualDisplay === display, self.virtualDisplayRun == run,
          self.virtualDisplayGrace == grace
        else { return .superseded }
        guard grace.isExpired(at: now) else { return .notYet }
        self.virtualDisplay = nil
        self.virtualDisplayRun = nil
        self.virtualDisplayOwnerKey = nil
        self.virtualDisplayRequest = nil
        self.virtualDisplayGrace = nil
        return .expired
      }
      switch expiry {
      case .superseded:
        return
      case .notYet:
        self.scheduleVirtualDisplayExpiry(display: display, run: run, grace: grace)
      case .expired:
        display.destroy()
      }
    }
  }

  private func installCaptureWait(
    _ task: Task<Void, Never>, semaphore: DispatchSemaphore, id: UUID, run: Int
  ) -> Bool {
    stateLock.withLock { _ in
      guard isActive, activeRun == run else { return false }
      captureWaitID = id
      captureWaitCancellation = {
        task.cancel()
        semaphore.signal()
      }
      return true
    }
  }

  private func clearCaptureWait(id: UUID) {
    stateLock.withLock { _ in
      if captureWaitID == id {
        captureWaitID = nil
        captureWaitCancellation = nil
      }
    }
  }

  private func trackSocket(
    _ socket: SocketTransport, run: Int, expectedConnectGeneration: UInt64? = nil
  ) -> Bool {
    stateLock.withLock { _ in
      guard isActive, activeRun == run,
        expectedConnectGeneration == nil || connectGeneration == expectedConnectGeneration
      else {
        socket.close()
        return false
      }
      activeSockets[ObjectIdentifier(socket)] = socket
      return true
    }
  }

  private func untrackSocket(_ socket: SocketTransport) {
    stateLock.withLock { _ in
      activeSockets.removeValue(forKey: ObjectIdentifier(socket))
      if socketTransport === socket {
        socketTransport = nil
        recordConnection = nil
        captureSender = nil
      }
    }
  }

  private func isInstalledSocket(_ socket: SocketTransport) -> Bool {
    stateLock.withLock { _ in
      return socketTransport === socket
    }
  }

  private func currentRun() -> Int {
    stateLock.withLock { _ in
      return activeRun
    }
  }

  private func isRunActive(_ run: Int) -> Bool {
    stateLock.withLock { _ in
      return isActive && activeRun == run
    }
  }

  private func isConnectGenerationCurrent(_ generation: UInt64) -> Bool {
    stateLock.withLock { _ in
      return connectGeneration == generation
    }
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
      let isCurrent = self.stateLock.withLock { _ in
        let isCurrent = self.isActive && self.activeRun == run
          && self.socketTransport === socket
          && (expectedConnectGeneration == nil
            || self.connectGeneration == expectedConnectGeneration)
        return isCurrent
      }
      guard isCurrent else { return }
      self.resetStatistics()
      self.connecting = false
      self.connected = true
      self.remoteName = name
      self.explorationMessage = nil
      self.sessionRole = self.sessionRoleSnapshot
      if self.sessionRole == .main, let interfaceName {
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
        if self.sessionRole == .secondary {
          self.adoptSecondaryConnectionInterface(interfaceName)
        }
      } else {
        self.status = L10n.string("接続中")
      }
      if self.sessionRole == .secondary {
        self.status = L10n.string("接続中。映像の設定: Main に従う")
      }
    }
  }

  func returnToPeerList(error: Error?, userInitiated: Bool) {
    releaseMainSession()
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
      let closed: (Bool, ScreenCaptureSender?, VirtualDisplay?)? = self.stateLock.withLock { _ in
        let identifier = ObjectIdentifier(socket)
        guard self.activeSockets[identifier] != nil || self.socketTransport === socket else {
          return nil
        }
        self.activeSockets.removeValue(forKey: identifier)
        let intentional = self.intentionalSockets.remove(identifier) != nil
        let isCurrentSocket = self.socketTransport === socket
        guard isCurrentSocket || self.socketTransport == nil && self.connecting else {
          return nil
        }
        if isCurrentSocket {
          self.recordConnection = nil
          self.socketTransport = nil
        }
        let sender = isCurrentSocket ? self.captureSender : nil
        if isCurrentSocket { self.captureSender = nil }
        let display: VirtualDisplay?
        if isCurrentSocket, self.virtualDisplayRun == run,
          intentional || Self.isPeerRequestedDisconnect(error)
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
        return (intentional, sender, display)
      }
      guard let (intentional, sender, display) = closed else {
        // Keep a failed or superseded Main attempt from blocking incoming connections.
        if !self.connected && !self.connecting { self.releaseMainSession() }
        return
      }
      self.stopClipboardPolling()
      sender?.stop()
      self.audioPlayer.stop()
      self.stopSecondaryAudio()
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
    inputMetricsLock.withLock { _ in
      inputLatencyLedger.reset()
    }
    pendingInputSequenceLock.withLock { _ in
      pendingSecondaryInputSequences.removeAll(keepingCapacity: true)
      pendingSecondaryInputSequence = nil
    }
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
