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

  var id: String { "\(address)-\(key.base64EncodedString())" }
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

private struct PeerRequestedDisconnect: Error {}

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
  private var sender: ScreenCaptureSender

  init(selection: DisplaySelection, sender: ScreenCaptureSender) {
    selectionState = DisplaySelectionState(selection: selection)
    self.sender = sender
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

  func senderSnapshot() -> ScreenCaptureSender {
    lock.lock()
    defer { lock.unlock() }
    return sender
  }

  func replaceSender(_ sender: ScreenCaptureSender) {
    lock.lock()
    self.sender = sender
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

final class RemoteSessionModel: ObservableObject {
  @Published private(set) var settings = SessionSettings(
    role: .main, interfaceName: "bridge0", compression: .none, maximumInFlight: 3,
    clipboardSharingEnabled: true)
  @Published private(set) var peers: [DiscoveredPeer] = []
  @Published private(set) var status = "停止中"
  @Published private(set) var connected = false
  @Published private(set) var connecting = false
  @Published private(set) var reconnecting = false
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
  @Published var overlayVisible = true
  @Published private(set) var approvalSAS: String?
  var onApprovalRequested: (() -> Void)?
  @Published private(set) var availableDisplays: [DisplayDescriptor] = []
  @Published private(set) var selectedDisplay: DisplaySelection?

  private let bootstrapQueue = DispatchQueue(label: "com.mtkg.macRemote.bootstrap")
  private let discoveryQueue = DispatchQueue(label: "com.mtkg.macRemote.discovery", qos: .utility)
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
  private let inputQueueLock = NSLock()
  private let inputMetricsLock = NSLock()
  private let pendingInputSequenceLock = NSLock()
  private var inputQueue: [QueuedInputEvent] = []
  private var inputQueueGeneration: UInt64 = 0
  private var inputDrainScheduled = false
  private var clipboardPollTimer: DispatchSourceTimer?
  private var inputPostingPermissionTimer: DispatchSourceTimer?
  private var clipboardPollingConnectionID: ObjectIdentifier?
  private var clipboardSyncState = ClipboardSyncState()
  private let clipboardPasteboard: ClipboardPasteboard
  private var activeRun = 0
  private var isActive = false
  private var beaconStopSemaphore: DispatchSemaphore?
  private var tcpListener: TCPListener?
  private var beaconListener: BeaconListener?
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
  private let identityService: String
  private let peerService: String
  private let beaconPort: UInt16
  private let tcpPort: UInt16
  private let beaconDestinationAddress: String?
  private let screenPermissionCheck: () -> Bool
  private let identityStore: IdentityStoreProtocol
  private let allowsTestSessions: Bool
  private let videoLogger = Logger(subsystem: "com.mtkg.macRemote", category: "video")
  private var keychainReady = false
  private var mainStatistics = MainFrameStatistics(now: DispatchTime.now().uptimeNanoseconds)
  private var mainLogWindowStart = DispatchTime.now().uptimeNanoseconds
  private var mainDiagnosticReceived = 0
  private var mainDiagnosticAcked = 0
  private var lastPeer: DiscoveredPeer?
  private var reconnectAttempt = 0
  private var reconnectGeneration: UInt64 = 0
  private var reconnectWorkItem: DispatchWorkItem?
  private var receivedVideoBytes: UInt64 = 0
  private var receiveRateWindowStart = DispatchTime.now().uptimeNanoseconds
  private var nextInputSequence: UInt64 = 1
  private var inputLatencyLedger = InputLatencyLedger(sampleCapacity: 50, pendingCapacity: 128)
  private var pendingSecondaryInputSequences: [(sequence: UInt64, replayedAt: UInt64)] = []
  let surfacePresenter = RemoteSurfacePresenter()
  private let inputReplayer = InputReplayer()

  init(
    identityService: String = "com.mtkg.macRemote.identity",
    peerService: String = "com.mtkg.macRemote.peer",
    beaconPort: UInt16 = Discovery.port,
    tcpPort: UInt16 = Discovery.tcpPort,
    beaconDestinationAddress: String? = nil,
    screenPermissionCheck: @escaping () -> Bool = CGPreflightScreenCaptureAccess,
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
    self.identityStore = identityStore
    self.allowsTestSessions = allowsTestSessions
    self.clipboardPasteboard =
      clipboardPasteboard
      ?? (IdentityStoreProvider.isTestHost
        ? MemoryClipboardPasteboard() : SystemClipboardPasteboard())
  }

  deinit {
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

  func start(settings: SessionSettings) {
    stop()
    self.settings = settings
    if IdentityStoreProvider.isTestHost && !allowsTestSessions {
      status = "テストホストでは停止中"
      return
    }
    screenPermissionGranted = false
    let hasInputPostingPermission = settings.role == .main || canPostInputEvents()
    setInputPostingPermissionSnapshot(hasInputPostingPermission)
    inputPostingPermissionGranted = hasInputPostingPermission
    setPermissionSnapshot(false)
    stateLock.lock()
    activeRun += 1
    let run = activeRun
    isActive = true
    let stopSemaphore = DispatchSemaphore(value: 0)
    beaconStopSemaphore = stopSemaphore
    stateLock.unlock()
    status = settings.role == .main ? "Secondaryを検索中" : "Secondary待機中"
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
          run: run, identity: identity, settings: settings, stopSemaphore: stopSemaphore)
        if settings.role == .secondary {
          self.startSecondary(
            run: run, identity: identity, settings: settings, stopSemaphore: stopSemaphore)
        }
      } catch {
        self.stateLock.lock()
        self.keychainReady = false
        self.stateLock.unlock()
        let status = (error as NSError).code
        self.publishStatus("キーチェーンにアクセスできませんでした（\(status)）", run: run)
      }
    }
  }

  func restart(settings: SessionSettings) {
    start(settings: settings)
  }

  func stop() {
    stopClipboardPolling()
    stopInputPostingPermissionRefresh()
    reconnectWorkItem?.cancel()
    reconnectWorkItem = nil
    reconnectAttempt = 0
    reconnecting = false
    connecting = false
    lastPeer = nil
    stateLock.lock()
    reconnectGeneration &+= 1
    isActive = false
    activeRun += 1
    let listener = tcpListener
    let beaconListener = beaconListener
    let sockets = Array(activeSockets.values)
    intentionalSockets.removeAll()
    let sender = captureSender
    let connection = recordConnection
    let wasMain = settings.role == .main
    let display = virtualDisplay
    let cancelCaptureWait = captureWaitCancellation
    let stopSemaphore = beaconStopSemaphore
    beaconStopSemaphore = nil
    tcpListener = nil
    self.beaconListener = nil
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

    resetInputQueue()
    if wasMain, let connection {
      sendQueue.async {
        try? connection.send(
          .input, InputEvent.allKeysUp(timestamp: DispatchTime.now().uptimeNanoseconds).encoded)
      }
    }
    inputReplayer.suspend(timestamp: DispatchTime.now().uptimeNanoseconds)

    listener?.close()
    beaconListener?.close()
    for socket in sockets { socket.close() }
    sender?.stop()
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
    status = "停止中"
  }

  func requestScreenPermission() {
    screenPermissionGranted = CGRequestScreenCaptureAccess()
    setPermissionSnapshot(screenPermissionGranted)
    if screenPermissionGranted {
      status = connected ? "接続中: \(remoteName)" : "画面収録を許可済み。Secondary待機中"
      stateLock.lock()
      let sender = captureSender
      stateLock.unlock()
      sender?.start()
    } else {
      status = "システム設定で画面収録を許可してください"
    }
  }

  func requestInputPostingPermission() {
    inputPostingPermissionGranted = CGRequestPostEventAccess()
    setInputPostingPermissionSnapshot(inputPostingPermissionGranted)
    if !inputPostingPermissionGranted {
      status = "システム設定でキーとマウスの操作を許可してください"
      if let settingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
      {
        NSWorkspace.shared.open(settingsURL)
      }
    } else {
      status = connected ? "接続中: \(remoteName)" : "キーとマウスの操作を許可済み"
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
      let trusted = canPostInputEvents()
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
        if self.status.contains("キーとマウスの操作") {
          self.status = self.connected ? "接続中: \(self.remoteName)" : "Secondary待機中"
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

  func releaseAllInput() {
    sendInputEvent(.allKeysUp(timestamp: DispatchTime.now().uptimeNanoseconds))
  }

  func toggleFullScreen() {
    guard settings.role == .main,
      let window = NSApp.keyWindow ?? NSApp.mainWindow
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
          let notice = "クリップボードが大きすぎるため送りませんでした"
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
    sendQueue.async { [weak self] in
      guard let self else { return }
      let current = self.currentConnection()
      guard let connection = current.0, self.isRunActive(current.1) else { return }
      try? connection.send(
        .input, InputEvent.allKeysUp(timestamp: DispatchTime.now().uptimeNanoseconds).encoded)
      try? connection.send(.control, ControlMessage.selectDisplay(valid).encoded)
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
    let attemptGeneration = reconnectGeneration
    stateLock.unlock()
    guard settings.role == .main, isKeychainReady, !connecting, !connected else { return }
    resetInputQueue()
    stopClipboardPolling()
    let isReconnectAttempt = reconnecting
    lastPeer = peer
    reconnectWorkItem?.cancel()
    reconnectWorkItem = nil
    selectedDisplay = nil
    availableDisplays = []
    displayTransitioning = true
    importantNotice = nil
    connecting = true
    status = "\(peer.name) に接続中"
    videoLogger.info(
      "connect start reconnect=\(isReconnectAttempt, privacy: .public) generation=\(attemptGeneration, privacy: .public)"
    )
    let run = currentRun()
    let currentSettings = settings
    let interface = LinkInterface(name: currentSettings.interfaceName)
    let request: DisplayRequest
    do {
      request = try Self.displayRequest(for: NSScreen.main ?? NSScreen.screens.first)
    } catch {
      connecting = false
      status = "画面サイズを取得できませんでした: \(error.localizedDescription)"
      return
    }
    connectionQueue.async { [weak self] in
      guard let self else { return }
      var socket: SocketTransport?
      do {
        let connectedSocket = try SocketTransport.connect(
          host: peer.address, port: self.tcpPort, interface: interface)
        socket = connectedSocket
        guard self.trackSocket(
          connectedSocket, run: run, expectedReconnectGeneration: attemptGeneration)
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
            expectedReconnectGeneration: attemptGeneration)
        else {
          self.untrackSocket(connectedSocket)
          return
        }
        try result.0.send(.control, ControlMessage.displayRequest(request).encoded)
        self.publishConnected(
          name: peer.name, run: run, socket: connectedSocket,
          expectedReconnectGeneration: attemptGeneration)
        self.receiveMain(connection: result.0, socket: connectedSocket, run: run)
      } catch {
        socket?.close()
        if isReconnectAttempt {
          if let socket { self.untrackSocket(socket) }
          DispatchQueue.main.async {
            guard self.isRunActive(run), self.reconnecting,
              self.isReconnectGenerationCurrent(attemptGeneration),
              self.shouldContinueReconnect(after: error)
            else {
              if self.isRunActive(run), self.isReconnectGenerationCurrent(attemptGeneration) {
                self.cancelReconnect()
              }
              return
            }
            self.connecting = false
            self.scheduleReconnectAttempt()
          }
        } else if let socket {
          self.publishDisconnected(error: error, run: run, socket: socket)
        } else {
          DispatchQueue.main.async {
            guard self.isRunActive(run),
              self.isReconnectGenerationCurrent(attemptGeneration)
            else { return }
            self.connecting = false
          }
        }
      }
    }
  }

  func cancelReconnect() {
    reconnectWorkItem?.cancel()
    reconnectWorkItem = nil
    stateLock.lock()
    reconnectGeneration &+= 1
    let sockets = Array(activeSockets.values)
    for socket in sockets { intentionalSockets.insert(ObjectIdentifier(socket)) }
    stateLock.unlock()
    sockets.forEach { $0.close() }
    reconnecting = false
    connecting = false
    reconnectAttempt = 0
    lastPeer = nil
    cancelApproval()
    selectedDisplay = nil
    availableDisplays = []
    receivedStream = nil
    displayTransitioning = false
    surfacePresenter.clear()
    status = "切断されました"
  }

  func disconnect() {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in self?.disconnect() }
      return
    }
    if reconnecting {
      cancelReconnect()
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
    reconnectWorkItem?.cancel()
    reconnectWorkItem = nil
    reconnectGeneration &+= 1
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
      connecting = false
      reconnecting = false
      connected = false
      lastPeer = nil
      displayTransitioning = false
      importantNotice = nil
      availableDisplays = []
      selectedDisplay = nil
      receivedStream = nil
      surfacePresenter.clear()
      inputReplayer.suspend(timestamp: DispatchTime.now().uptimeNanoseconds)
      status = "切断されました"
    }
  }

  private func scheduleReconnectAttempt() {
    guard reconnecting, !connecting, !connected, let peer = lastPeer else { return }
    reconnectWorkItem?.cancel()
    let delay = ReconnectPolicy.delay(attempt: reconnectAttempt)
    reconnectAttempt += 1
    let item = DispatchWorkItem { [weak self] in
      guard let self, self.reconnecting, !self.connected, !self.connecting else { return }
      self.connect(to: self.peers.first(where: { $0.key == peer.key }) ?? peer)
    }
    reconnectWorkItem = item
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
  }

  private func shouldContinueReconnect(after error: Error) -> Bool {
    guard let remoteError = error as? RemoteError else { return true }
    switch remoteError {
    case .authenticationFailed, .versionMismatch, .peerRequestedDisconnect:
      return false
    default:
      return true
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

  private func startDiscovery(
    run: Int, identity: HandshakeIdentity, settings: SessionSettings,
    stopSemaphore: DispatchSemaphore
  ) {
    discoveryQueue.async { [weak self] in
      guard let self else { return }
      let interface = LinkInterface(name: settings.interfaceName)
      let listener: BeaconListener
      do {
        listener = try BeaconListener(
          interface: interface, ownKey: identity.publicKey, port: self.beaconPort)
      } catch {
        self.publishStatus("検索中: \(error.localizedDescription)", run: run)
        return
      }
      self.stateLock.lock()
      guard self.isActive, self.activeRun == run else {
        self.stateLock.unlock()
        listener.close()
        return
      }
      self.beaconListener = listener
      self.stateLock.unlock()

      var observations: [Data: PeerObservation] = [:]
      while self.isRunActive(run) {
        do {
          var newlyObservedPeerKey: Data?
          if let (beacon, address) = try listener.receiveNext(timeout: 1),
            self.isRunActive(run)
          {
            guard let key = Data(base64Encoded: beacon.key),
              beacon.role != settings.role.rawValue
            else { continue }
            self.peerLock.lock()
            self.peerNames[key] = beacon.name
            self.peerLock.unlock()
            if settings.role == .main, beacon.role == "secondary" {
              newlyObservedPeerKey = key
              let peer = DiscoveredPeer(
                name: beacon.name,
                address: address,
                interfaceName: interface.name,
                key: key,
                ready: beacon.ready,
                proto: beacon.proto)
              observations[key] = PeerObservation(
                peer: peer, lastSeen: ProcessInfo.processInfo.systemUptime)
            }
          }
          let now = ProcessInfo.processInfo.systemUptime
          observations = observations.filter { now - $0.value.lastSeen <= 4 }
          self.publishPeers(
            observations.values.map(\.peer), run: run,
            newlyObservedPeerKey: newlyObservedPeerKey)
        } catch {
          guard self.isRunActive(run) else { return }
          self.publishStatus("検索中: \(error.localizedDescription)", run: run)
          if stopSemaphore.wait(timeout: .now() + 1) == .success { return }
        }
      }
      listener.close()
    }
  }

  private func startSecondary(
    run: Int, identity: HandshakeIdentity, settings: SessionSettings,
    stopSemaphore: DispatchSemaphore
  ) {
    let interface = LinkInterface(name: settings.interfaceName)
    acceptQueue.async { [weak self] in
      guard let self else { return }
      do {
        try interface.validate()
        let listener = try TCPListener(interface: interface, port: self.tcpPort)
        self.stateLock.lock()
        guard self.isActive, self.activeRun == run else {
          self.stateLock.unlock()
          listener.close()
          return
        }
        self.tcpListener = listener
        self.stateLock.unlock()
        self.publishStatus("ビーコン送信中。Mainからの接続を待っています", run: run)
        self.beaconQueue.async { [weak self] in
          self?.broadcastBeacons(
            run: run, identity: identity, interface: interface, stopSemaphore: stopSemaphore)
        }
        while self.isRunActive(run) {
          do {
            let socket = try listener.accept()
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
                claimID: claimID)
            }
          } catch {
            if self.isRunActive(run) {
              self.publishStatus("接続待機中: \(error.localizedDescription)", run: run)
              if stopSemaphore.wait(timeout: .now() + 0.5) == .success { return }
            }
          }
        }
      } catch {
        self.publishStatus("待ち受けエラー: \(error.localizedDescription)", run: run)
      }
    }
  }

  private func handleSecondary(
    socket: SocketTransport, identity: HandshakeIdentity, run: Int, settings: SessionSettings,
    claimID: UUID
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
      let requestedSelection = try DisplayNegotiation.receiveSelection(over: result.0)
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
        connection: result.0, socket: socket, settings: settings, run: run,
        requestedDisplay: requestedDisplay, requestedDisplayScale: UInt32(request.scale),
        requestedPixelSize: requestedPixelSize)
      guard installConnection(result.0, socket: socket, sender: createdSender, run: run) else {
        createdSender.stop()
        throw VirtualDisplayError.cancelled
      }
      sender = createdSender
      publishConnected(name: name, run: run, socket: socket)
      if hasScreenPermission {
        createdSender.start()
      } else {
        publishStatus("画面収録の許可が必要です", run: run)
      }
      if !hasInputPostingPermission {
        publishStatus("キーとマウスの操作の許可が必要です。映像のみ表示しています", run: run)
      }
      let captureState = SecondaryCaptureState(selection: selection, sender: createdSender)
      activeCaptureState = captureState
      preserveVirtualDisplay = receiveSecondary(
        connection: result.0, socket: socket, captureState: captureState, request: request,
        initialList: initialList, settings: settings, run: run)
    } catch {
      socket.close()
      untrackSocket(socket)
      publishStatus("接続待機中: \(error.localizedDescription)", run: run)
    }
  }

  private func makeSecondarySender(
    connection: RecordConnection, socket: SocketTransport, settings: SessionSettings, run: Int,
    requestedDisplay: SCDisplay?, requestedDisplayScale: UInt32?, requestedPixelSize: CGSize?,
    initialFrameNumber: UInt32 = 0
  ) -> ScreenCaptureSender {
    ScreenCaptureSender(
      connection: connection,
      compression: settings.compression,
      maximumInFlight: settings.maximumInFlight,
      requestedDisplay: requestedDisplay,
      requestedDisplayScale: requestedPixelSize == nil
        ? nil : CGFloat(requestedDisplayScale ?? 1),
      requestedPixelSize: requestedPixelSize,
      initialFrameNumber: initialFrameNumber,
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
    run: Int, identity: HandshakeIdentity, interface: LinkInterface,
    stopSemaphore: DispatchSemaphore
  ) {
    while isRunActive(run) {
      do {
        let beacon = Beacon(
          role: "secondary", name: Self.deviceName, key: identity.publicKey,
          ready: hasScreenPermission)
        let data = try JSONEncoder().encode(beacon)
        try Discovery.broadcast(
          data, interface: interface, port: beaconPort,
          destinationAddress: beaconDestinationAddress)
      } catch {
        publishStatus("ビーコン送信エラー: \(error.localizedDescription)", run: run)
      }
      if stopSemaphore.wait(timeout: .now() + 1) == .success { return }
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
        case .bye:
          throw PeerRequestedDisconnect()
        case .selectDisplay(let requested):
          let latestList = (try? currentDisplayList()) ?? initialList
          let revision = captureState.request(requested, list: latestList)
          displayQueue.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
            guard let self, captureState.accepts(revision), self.isRunActive(run) else { return }
            self.reconfigureSecondary(
              requested: captureState.snapshot().0 ?? requested, revision: revision,
              captureState: captureState, request: request, list: latestList,
              connection: connection, socket: socket, settings: settings, run: run)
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
        try? connection.send(.control, ControlMessage.notice(error.localizedDescription).encoded)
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
    var receivedInitialDisplayList = false
    defer {
      stopClipboardPolling()
      displayPool?.abortFrame()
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
            displayPool = try IOSurfaceFramePool(stream: stream)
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
          case .notice(let message):
            DispatchQueue.main.async { [weak self] in
              guard let self, self.isRunActive(run) else { return }
              self.status = message
              if message.contains("キーとマウスの操作") || message.contains("仮想ディスプレイ") {
                self.importantNotice = message.contains("有効") ? nil : message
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
                self.status = "選択した画面が外れたためメイン画面に切り替えました"
                self.displayTransitioning = true
              }
            }
            if decision.shouldSend {
              resetInputQueue()
              DispatchQueue.main.sync { [weak self] in
                self?.displayTransitioning = true
              }
              sendQueue.sync {
                try? DisplayNegotiation.send(decision, over: connection)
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

  private static func describeRecord(_ channel: RecordChannel, _ payload: Data) -> String {
    if channel == .clipboard || channel == .input {
      let kind = payload.first.map { String($0) } ?? "none"
      return "\(channel) len=\(payload.count) type=\(kind)"
    }
    let head = payload.prefix(24).map { String(format: "%02x", $0) }.joined()
    return "\(channel) len=\(payload.count) head=\(head)"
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
    _ surface: IOSurface, frame: UInt32, decodedAt: UInt64, connection: RecordConnection,
    socket: SocketTransport, run: Int
  ) {
    guard isRunActive(run) else { return }
    surfacePresenter.display(surface) { [weak self] in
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
    expectedReconnectGeneration: UInt64? = nil, requireInstalledSocket: Bool = false
  ) -> Bool {
    stateLock.lock()
    guard isActive, activeRun == run,
      expectedReconnectGeneration == nil || reconnectGeneration == expectedReconnectGeneration,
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
    _ socket: SocketTransport, run: Int, expectedReconnectGeneration: UInt64? = nil
  ) -> Bool {
    stateLock.lock()
    defer { stateLock.unlock() }
    guard isActive, activeRun == run,
      expectedReconnectGeneration == nil || reconnectGeneration == expectedReconnectGeneration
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

  private func isReconnectGenerationCurrent(_ generation: UInt64) -> Bool {
    stateLock.lock()
    defer { stateLock.unlock() }
    return reconnectGeneration == generation
  }

  private func publishPeers(
    _ peers: [DiscoveredPeer], run: Int, newlyObservedPeerKey: Data? = nil
  ) {
    DispatchQueue.main.async { [weak self] in
      guard let self, self.isRunActive(run) else { return }
      self.peers = peers.sorted {
        $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
      }
      if self.reconnecting, !self.connecting, let last = self.lastPeer,
        let newlyObservedPeerKey,
        newlyObservedPeerKey == last.key,
        let matching = peers.first(where: { $0.key == last.key && $0.ready && $0.versionMatches })
      {
        self.connect(to: matching)
      }
    }
  }

  private func publishConnected(
    name: String, run: Int, socket: SocketTransport,
    expectedReconnectGeneration: UInt64? = nil
  ) {
    DispatchQueue.main.async {
      self.stateLock.lock()
      let isCurrent = self.isActive && self.activeRun == run
        && self.socketTransport === socket
        && (expectedReconnectGeneration == nil
          || self.reconnectGeneration == expectedReconnectGeneration)
      self.stateLock.unlock()
      guard isCurrent else { return }
      self.resetStatistics()
      self.connecting = false
      self.connected = true
      self.reconnecting = false
      self.reconnectAttempt = 0
      self.reconnectWorkItem?.cancel()
      self.reconnectWorkItem = nil
      self.remoteName = name
      self.status = "接続中"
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
      let wasEstablished = isCurrentSocket && self.connected
      let reconnectReason: ReconnectPolicy.Reason
      if intentional {
        reconnectReason = .userDisconnect
      } else if Self.isPeerRequestedDisconnect(error) {
        reconnectReason = .peerBye
      } else if let remoteError = error as? RemoteError, remoteError == .versionMismatch {
        reconnectReason = .versionMismatch
      } else if let remoteError = error as? RemoteError, remoteError == .authenticationFailed {
        reconnectReason = .pairingRejected
      } else {
        reconnectReason = .unexpected
      }
      let shouldReconnect = self.settings.role == .main
        && ReconnectPolicy.shouldReconnect(
          reason: reconnectReason,
          wasEstablished: wasEstablished)
      if shouldReconnect { self.lastPeer = self.lastPeer ?? self.peers.first(where: { $0.name == self.remoteName }) }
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
      self.inputReplayer.suspend(timestamp: DispatchTime.now().uptimeNanoseconds)
      self.resetInputQueue()
      display?.destroy()
      self.connected = false
      self.connecting = false
      self.reconnecting = shouldReconnect
      self.displayTransitioning = false
      self.remoteName = ""
      self.availableDisplays = []
      self.selectedDisplay = nil
      if !shouldReconnect {
        self.surfacePresenter.clear()
        self.receivedStream = nil
      }
      self.resetStatistics()
      self.status = shouldReconnect ? "再接続中…" : "切断されました: \(error.localizedDescription)"
      if shouldReconnect { self.scheduleReconnectAttempt() }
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
