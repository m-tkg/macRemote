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
    role: .main, interfaceName: "bridge0", compression: .none, maximumInFlight: 3)
  @Published private(set) var peers: [DiscoveredPeer] = []
  @Published private(set) var status = "停止中"
  @Published private(set) var connected = false
  @Published private(set) var connecting = false
  @Published private(set) var remoteName = ""
  @Published private(set) var receivedStream: StreamStart?
  @Published private(set) var aspectRatio: CGFloat = 16.0 / 9.0
  @Published private(set) var screenPermissionGranted = false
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
  private var activeRun = 0
  private var isActive = false
  private var beaconStopSemaphore: DispatchSemaphore?
  private var tcpListener: TCPListener?
  private var beaconListener: BeaconListener?
  private var recordConnection: RecordConnection?
  private var socketTransport: SocketTransport?
  private var activeSockets: [ObjectIdentifier: SocketTransport] = [:]
  private var identity: HandshakeIdentity?
  private var captureSender: ScreenCaptureSender?
  private var virtualDisplay: VirtualDisplay?
  private var virtualDisplayRun: Int?
  private var logicalMainDisplayID: UInt32?
  private var captureWaitID: UUID?
  private var captureWaitCancellation: (() -> Void)?
  private var peerNames: [Data: String] = [:]
  private var approvalSemaphore: DispatchSemaphore?
  private var approvalResult = false
  private var approvalID: UUID?
  private var secondaryClaimID: UUID?
  private var permissionSnapshot = false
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
  let surfacePresenter = RemoteSurfacePresenter()

  init(
    identityService: String = "com.mtkg.macRemote.identity",
    peerService: String = "com.mtkg.macRemote.peer",
    beaconPort: UInt16 = Discovery.port,
    tcpPort: UInt16 = Discovery.tcpPort,
    beaconDestinationAddress: String? = nil,
    screenPermissionCheck: @escaping () -> Bool = CGPreflightScreenCaptureAccess,
    identityStore: IdentityStoreProtocol = IdentityStoreProvider.current,
    allowsTestSessions: Bool = false
  ) {
    self.identityService = identityService
    self.peerService = peerService
    self.beaconPort = beaconPort
    self.tcpPort = tcpPort
    self.beaconDestinationAddress = beaconDestinationAddress
    self.screenPermissionCheck = screenPermissionCheck
    self.identityStore = identityStore
    self.allowsTestSessions = allowsTestSessions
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
    setPermissionSnapshot(false)
    stateLock.lock()
    activeRun += 1
    let run = activeRun
    isActive = true
    let stopSemaphore = DispatchSemaphore(value: 0)
    beaconStopSemaphore = stopSemaphore
    stateLock.unlock()
    status = settings.role == .main ? "Secondaryを検索中" : "Secondary待機中"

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
    stateLock.lock()
    isActive = false
    activeRun += 1
    let listener = tcpListener
    let beaconListener = beaconListener
    let sockets = Array(activeSockets.values)
    let sender = captureSender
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
    captureWaitCancellation = nil
    captureWaitID = nil
    keychainReady = false
    identity = nil
    stateLock.unlock()
    stopSemaphore?.signal()

    listener?.close()
    beaconListener?.close()
    for socket in sockets { socket.close() }
    sender?.stop()
    cancelCaptureWait?()
    display?.destroy()
    cancelApproval()
    connected = false
    connecting = false
    surfacePresenter.clear()
    receivedStream = nil
    availableDisplays = []
    selectedDisplay = nil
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

  func selectDisplay(_ selection: DisplaySelection) {
    guard settings.role == .main, connected,
      let list = try? DisplayList(displays: availableDisplays)
    else { return }
    let valid = DisplaySelectionResolver.valid(selection, in: list)
    selectedDisplay = valid
    saveDisplayPreference(valid, list: list)
    sendQueue.async { [weak self] in
      guard let self else { return }
      self.stateLock.lock()
      let connection = self.recordConnection
      let run = self.activeRun
      self.stateLock.unlock()
      guard let connection, self.isRunActive(run) else { return }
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
    stateLock.unlock()
    guard settings.role == .main, isKeychainReady, !connecting, !connected else { return }
    connecting = true
    status = "\(peer.name) に接続中"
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
        guard self.trackSocket(connectedSocket, run: run) else { return }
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
            result.0, socket: connectedSocket, sender: nil, run: run)
        else {
          self.untrackSocket(connectedSocket)
          return
        }
        try result.0.send(.control, ControlMessage.displayRequest(request).encoded)
        self.publishConnected(name: peer.name, run: run)
        self.receiveMain(connection: result.0, socket: connectedSocket, run: run)
      } catch {
        socket?.close()
        if let socket {
          self.publishDisconnected(error: error, run: run, socket: socket)
        }
      }
    }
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
          self.publishPeers(observations.values.map(\.peer), run: run)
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
    defer {
      sender?.stop()
      socket.close()
      untrackSocket(socket)
      if let display = takeVirtualDisplay(run: run) { display.destroy() }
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
        identityStore: identityStore)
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
      let (selectionChannel, selectionPayload) = try result.0.receive()
      guard selectionChannel == .control,
        case .selectDisplay(let requestedSelection) = try ControlMessage.decode(selectionPayload)
      else { throw RemoteError.invalidRecord }
      var selection = DisplaySelectionResolver.valid(requestedSelection, in: initialList)
      var requestedDisplay: SCDisplay?
      var requestedPixelSize: CGSize?
      if case .virtual = selection {
        do {
          let created = try VirtualDisplay(
            request: request, isCancelled: { !self.isRunActive(run) })
          guard installVirtualDisplay(created, run: run) else {
            created.destroy()
            throw VirtualDisplayError.cancelled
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
        } catch {
          if let display = takeVirtualDisplay(run: run) { display.destroy() }
          selection = DisplaySelectionResolver.initial(from: initialList, previous: nil)
          try result.0.send(
            .control, ControlMessage.notice("仮想ディスプレイを作成できないためメイン画面に切り替えます").encoded)
        }
      }
      if case .physical(let displayID) = selection {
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
      guard isRunActive(run) else { throw VirtualDisplayError.cancelled }
      let createdSender = makeSecondarySender(
        connection: result.0, socket: socket, settings: settings, run: run,
        requestedDisplay: requestedDisplay, requestedDisplayScale: UInt32(request.scale),
        requestedPixelSize: requestedPixelSize)
      guard installConnection(result.0, socket: socket, sender: createdSender, run: run) else {
        createdSender.stop()
        throw VirtualDisplayError.cancelled
      }
      sender = createdSender
      publishConnected(name: name, run: run)
      if hasScreenPermission {
        createdSender.start()
      } else {
        publishStatus("画面収録の許可が必要です", run: run)
      }
      let captureState = SecondaryCaptureState(selection: selection, sender: createdSender)
      receiveSecondary(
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
  ) {
    do {
      while isRunActive(run) {
        let (channel, payload) = try connection.receive()
        guard channel == .control else { throw RemoteError.invalidRecord }
        switch try ControlMessage.decode(payload) {
        case .frameAck(let frame):
          captureState.acknowledge(frame)
        case .bye:
          throw RemoteError.authenticationFailed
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
      socket.close()
      captureState.senderSnapshot().stop()
      publishDisconnected(error: error, run: run, socket: socket)
    }
  }

  private func reconfigureSecondary(
    requested: DisplaySelection, revision: UInt64, captureState: SecondaryCaptureState,
    request: DisplayRequest, list: DisplayList, connection: RecordConnection,
    socket: SocketTransport, settings: SessionSettings, run: Int
  ) {
    guard captureState.accepts(revision), isRunActive(run) else { return }
    let previousSender = captureState.senderSnapshot()
    previousSender.stopAndWait()
    let nextFrameNumber = previousSender.nextFrameNumber
    if let oldDisplay = takeVirtualDisplay(run: run) { oldDisplay.destroy() }
    guard captureState.accepts(revision), isRunActive(run) else { return }

    var selection = DisplaySelectionResolver.valid(requested, in: list)
    var display: SCDisplay?
    var pixelSize: CGSize?
    if selection == .virtual {
      do {
        let virtual = try VirtualDisplay(
          request: request, isCancelled: { !self.isRunActive(run) })
        guard installVirtualDisplay(virtual, run: run) else {
          virtual.destroy()
          return
        }
        display = try waitForCaptureDisplay(virtual, run: run)
        pixelSize = CGSize(width: CGFloat(request.width), height: CGFloat(request.height))
      } catch {
        if let virtual = takeVirtualDisplay(run: run) { virtual.destroy() }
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
    guard captureState.accepts(revision), isRunActive(run), let display else { return }
    let sender = makeSecondarySender(
      connection: connection, socket: socket, settings: settings, run: run,
      requestedDisplay: display,
      requestedDisplayScale: pixelSize == nil ? nil : UInt32(request.scale),
      requestedPixelSize: pixelSize, initialFrameNumber: nextFrameNumber)
    captureState.replaceSender(sender)
    guard installConnection(connection, socket: socket, sender: sender, run: run) else {
      sender.stop()
      return
    }
    sender.start()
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
    var displayPool: IOSurfaceFramePool?
    defer { displayPool?.abortFrame() }
    do {
      while isRunActive(run) {
        let (channel, payload) = try connection.receive()
        switch channel {
        case .control:
          switch try ControlMessage.decode(payload) {
          case .streamStart(let stream):
            displayPool?.abortFrame()
            displayPool = try IOSurfaceFramePool(stream: stream)
            DispatchQueue.main.async { [weak self] in
              guard let self, self.isRunActive(run) else { return }
              self.receivedStream = stream
              self.aspectRatio = CGFloat(stream.width) / CGFloat(stream.height)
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
            }
          case .displayList(let list):
            var selection = DisplaySelectionResolver.initial(
              from: list, previous: previousDisplayPreference())
            var removedSelection = false
            var shouldSendSelection = true
            DispatchQueue.main.sync { [weak self] in
              guard let self, self.isRunActive(run) else { return }
              if let current = self.selectedDisplay {
                selection = DisplaySelectionResolver.valid(current, in: list)
                removedSelection = selection != current
                shouldSendSelection = removedSelection
              }
              self.availableDisplays = list.displays
              self.selectedDisplay = selection
              self.saveDisplayPreference(selection, list: list)
            }
            if removedSelection {
              DispatchQueue.main.async { [weak self] in
                guard let self, self.isRunActive(run) else { return }
                self.status = "選択した画面が外れたためメイン画面に切り替えました"
              }
            }
            if shouldSendSelection {
              try connection.send(.control, ControlMessage.selectDisplay(selection).encoded)
            }
          case .bye:
            throw RemoteError.authenticationFailed
          default:
            throw RemoteError.invalidRecord
          }
        case .video:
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
      socket.close()
      publishDisconnected(error: error, run: run, socket: socket)
    }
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
      self.logMainStatisticsIfNeeded()
      self.updateMainStatisticsIfNeeded()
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
      "main5s received=\(self.mainDiagnosticReceived, privacy: .public) acked=\(self.mainDiagnosticAcked, privacy: .public)"
    )
    mainDiagnosticReceived = 0
    mainDiagnosticAcked = 0
    mainLogWindowStart = now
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
    _ connection: RecordConnection, socket: SocketTransport, sender: ScreenCaptureSender?, run: Int
  ) -> Bool {
    stateLock.lock()
    guard isActive, activeRun == run else {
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

  private func installVirtualDisplay(_ display: VirtualDisplay, run: Int) -> Bool {
    stateLock.lock()
    guard isActive, activeRun == run, virtualDisplay == nil else {
      stateLock.unlock()
      return false
    }
    virtualDisplay = display
    virtualDisplayRun = run
    stateLock.unlock()
    return true
  }

  private func clearVirtualDisplay(run: Int) {
    stateLock.lock()
    if virtualDisplayRun == run {
      virtualDisplay = nil
      virtualDisplayRun = nil
    }
    stateLock.unlock()
  }

  private func takeVirtualDisplay(run: Int) -> VirtualDisplay? {
    stateLock.lock()
    defer { stateLock.unlock() }
    guard virtualDisplayRun == run else { return nil }
    let display = virtualDisplay
    virtualDisplay = nil
    virtualDisplayRun = nil
    return display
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

  private func trackSocket(_ socket: SocketTransport, run: Int) -> Bool {
    stateLock.lock()
    defer { stateLock.unlock() }
    guard isActive, activeRun == run else {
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

  private func publishPeers(_ peers: [DiscoveredPeer], run: Int) {
    DispatchQueue.main.async { [weak self] in
      guard let self, self.isRunActive(run) else { return }
      self.peers = peers.sorted {
        $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
      }
    }
  }

  private func publishConnected(name: String, run: Int) {
    DispatchQueue.main.async {
      guard self.isRunActive(run) else { return }
      self.connecting = false
      self.connected = true
      self.remoteName = name
      self.status = "接続中"
    }
  }

  private func publishDisconnected(error: Error, run: Int, socket: SocketTransport) {
    DispatchQueue.main.async { [weak self] in
      guard let self, self.isRunActive(run) else { return }
      self.stateLock.lock()
      let identifier = ObjectIdentifier(socket)
      guard self.activeSockets[identifier] != nil || self.socketTransport === socket else {
        self.stateLock.unlock()
        return
      }
      self.activeSockets.removeValue(forKey: identifier)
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
      if isCurrentSocket, self.virtualDisplayRun == run {
        display = self.virtualDisplay
        self.virtualDisplay = nil
        self.virtualDisplayRun = nil
      } else {
        display = nil
      }
      self.stateLock.unlock()
      sender?.stop()
      display?.destroy()
      self.connected = false
      self.connecting = false
      self.remoteName = ""
      self.surfacePresenter.clear()
      self.receivedStream = nil
      self.resetStatistics()
      self.status = "切断されました: \(error.localizedDescription)"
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
