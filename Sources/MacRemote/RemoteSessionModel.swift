import AppKit
import CoreGraphics
import CryptoKit
import Foundation
import IOSurface
import MacRemoteCore
import OSLog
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

  private let bootstrapQueue = DispatchQueue(label: "com.mtkg.macRemote.bootstrap")
  private let discoveryQueue = DispatchQueue(label: "com.mtkg.macRemote.discovery", qos: .utility)
  private let beaconQueue = DispatchQueue(label: "com.mtkg.macRemote.beacons", qos: .utility)
  private let acceptQueue = DispatchQueue(label: "com.mtkg.macRemote.accept", qos: .userInitiated)
  private let connectionQueue = DispatchQueue(
    label: "com.mtkg.macRemote.connections", qos: .userInitiated, attributes: .concurrent)
  private let sendQueue = DispatchQueue(label: "com.mtkg.macRemote.send", qos: .userInitiated)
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
  private var peerNames: [Data: String] = [:]
  private var approvalSemaphore: DispatchSemaphore?
  private var approvalResult = false
  private var approvalID: UUID?
  private var secondaryConnectionClaimed = false
  private var permissionSnapshot = false
  private let identityService: String
  private let peerService: String
  private let beaconPort: UInt16
  private let tcpPort: UInt16
  private let beaconDestinationAddress: String?
  private let screenPermissionCheck: () -> Bool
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
    screenPermissionCheck: @escaping () -> Bool = CGPreflightScreenCaptureAccess
  ) {
    self.identityService = identityService
    self.peerService = peerService
    self.beaconPort = beaconPort
    self.tcpPort = tcpPort
    self.beaconDestinationAddress = beaconDestinationAddress
    self.screenPermissionCheck = screenPermissionCheck
  }

  var approvalPresented: Binding<Bool> {
    Binding(
      get: { self.approvalSAS != nil },
      set: { if !$0 { self.resolveApproval(false) } })
  }

  func start(settings: SessionSettings) {
    stop()
    self.settings = settings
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
        let identity = try Self.loadIdentity(service: self.identityService)
        if let peers = try IdentityStore.load(service: self.peerService) {
          _ = try JSONDecoder().decode([PairedPeer].self, from: peers)
        }
        guard self.isRunActive(run) else { return }
        self.keychainReady = true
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
        self.keychainReady = false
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
    let stopSemaphore = beaconStopSemaphore
    beaconStopSemaphore = nil
    tcpListener = nil
    self.beaconListener = nil
    recordConnection = nil
    socketTransport = nil
    activeSockets.removeAll()
    captureSender = nil
    identity = nil
    stateLock.unlock()
    stopSemaphore?.signal()

    listener?.close()
    beaconListener?.close()
    for socket in sockets { socket.close() }
    sender?.stop()
    cancelApproval()
    stateLock.lock()
    secondaryConnectionClaimed = false
    stateLock.unlock()
    connected = false
    connecting = false
    surfacePresenter.clear()
    receivedStream = nil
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

  func connect(to peer: DiscoveredPeer) {
    guard settings.role == .main, keychainReady, !connecting, !connected else { return }
    connecting = true
    status = "\(peer.name) に接続中"
    let run = currentRun()
    let currentSettings = settings
    let interface = LinkInterface(name: currentSettings.interfaceName)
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
          service: self.peerService)
        guard self.isRunActive(run) else {
          connectedSocket.close()
          self.untrackSocket(connectedSocket)
          return
        }
        self.installConnection(result.0, socket: connectedSocket, sender: nil)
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
            self.stateLock.lock()
            let isBusy = self.secondaryConnectionClaimed
            if !isBusy { self.secondaryConnectionClaimed = true }
            self.stateLock.unlock()
            guard !isBusy else {
              socket.close()
              continue
            }
            guard self.trackSocket(socket, run: run) else {
              self.releaseSecondaryClaim()
              return
            }
            guard self.isRunActive(run) else {
              socket.close()
              self.releaseSecondaryClaim()
              return
            }
            self.connectionQueue.async { [weak self] in
              self?.handleSecondary(
                socket: socket, identity: identity, run: run, settings: settings)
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
    socket: SocketTransport, identity: HandshakeIdentity, run: Int, settings: SessionSettings
  ) {
    defer {
      releaseSecondaryClaim()
    }
    do {
      let name = socket.remoteAddress ?? "Main"
      let result = try Pairing.authenticate(
        socket: socket,
        identity: identity,
        role: "secondary",
        approve: { [weak self] sas in self?.requestApproval(sas, socket: socket) ?? false },
        peerNameForKey: { [weak self] key in self?.remotePeerName(for: key) ?? name },
        service: peerService)
      guard isRunActive(run) else {
        socket.close()
        untrackSocket(socket)
        return
      }
      let sender = ScreenCaptureSender(
        connection: result.0,
        compression: settings.compression,
        maximumInFlight: settings.maximumInFlight,
        onStatistics: { [weak self] summary, fps in
          self?.publishStatistics(summary, fps: fps, run: run)
          let milliFPS = UInt32(max(0, min(Double(UInt32.max), (fps * 1_000).rounded())))
          try? result.0.send(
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
      installConnection(result.0, socket: socket, sender: sender)
      publishConnected(name: name, run: run)
      if hasScreenPermission {
        sender.start()
      } else {
        publishStatus("画面収録の許可が必要です", run: run)
      }
      receiveSecondary(connection: result.0, socket: socket, sender: sender, run: run)
    } catch {
      socket.close()
      untrackSocket(socket)
      publishStatus("接続待機中: \(error.localizedDescription)", run: run)
    }
  }

  private func releaseSecondaryClaim() {
    stateLock.lock()
    secondaryConnectionClaimed = false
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
    connection: RecordConnection, socket: SocketTransport, sender: ScreenCaptureSender, run: Int
  ) {
    do {
      while isRunActive(run) {
        let (channel, payload) = try connection.receive()
        guard channel == .control else { throw RemoteError.invalidRecord }
        switch try ControlMessage.decode(payload) {
        case .frameAck(let frame):
          sender.acknowledge(frame)
        case .bye:
          throw RemoteError.authenticationFailed
        default:
          throw RemoteError.invalidRecord
        }
      }
    } catch {
      socket.close()
      sender.stop()
      publishDisconnected(error: error, run: run, socket: socket)
    }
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
    _ connection: RecordConnection, socket: SocketTransport, sender: ScreenCaptureSender?
  ) {
    stateLock.lock()
    recordConnection = connection
    socketTransport = socket
    captureSender = sender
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
      self.recordConnection = nil
      if self.socketTransport === socket { self.socketTransport = nil }
      let sender = self.captureSender
      if self.socketTransport == nil { self.captureSender = nil }
      self.stateLock.unlock()
      sender?.stop()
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

  private static func loadIdentity(service: String) throws -> HandshakeIdentity {
    if let raw = try IdentityStore.load(service: service),
      let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: raw)
    {
      return HandshakeIdentity(privateKey: key)
    }
    let key = Curve25519.KeyAgreement.PrivateKey()
    try IdentityStore.save(key.rawRepresentation, service: service)
    return HandshakeIdentity(privateKey: key)
  }

  private static func milliseconds(_ nanoseconds: UInt64) -> String {
    String(format: "%.1f ms", Double(nanoseconds) / 1_000_000)
  }

  private static var deviceName: String {
    Host.current().localizedName ?? ProcessInfo.processInfo.hostName
  }
}
