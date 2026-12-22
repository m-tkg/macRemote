import AVFoundation
import Combine
import CoreMedia
import CryptoKit
import Foundation
import MacRemoteCore
import OSLog
import Synchronization
import UIKit

/// A Secondary Mac found over Bonjour.
struct MobilePeer: Identifiable, Equatable {
  let record: BonjourPeerRecord
  /// The local interface the service was seen on, used to bind the connection.
  let interfaceName: String

  var id: Data { record.key }
  var name: String { record.name }
  var canConnect: Bool { record.ready && record.versionMatches }
  /// A Mac in another session can still be taken over after the user confirms.
  var canTakeOver: Bool { record.busy && record.versionMatches }
}

/// The Main side of one session on iPhone or iPad: discovery, pairing, video, audio and input.
final class MobileSession: ObservableObject {
  enum Phase: Equatable {
    case idle
    case connecting(String)
    case connected(String)
  }

  @Published private(set) var peers: [MobilePeer] = []
  @Published private(set) var phase: Phase = .idle
  @Published var status: String?
  @Published private(set) var approvalSAS: String?
  @Published private(set) var displays: [DisplayDescriptor] = []
  @Published private(set) var selectedDisplay: DisplaySelection?
  @Published private(set) var stream: StreamStart?
  @Published private(set) var transitioning = false
  @Published var audioEnabled: Bool {
    didSet {
      UserDefaults.standard.set(audioEnabled, forKey: "audioSharingEnabled")
      audioPlayer.setEnabled(audioEnabled)
      sendControl(.setAudioEnabled(audioEnabled))
    }
  }
  @Published var clipboardEnabled: Bool {
    didSet {
      UserDefaults.standard.set(clipboardEnabled, forKey: "clipboardSharingEnabled")
      clipboardState.refreshBaseline(changeCount: pasteboard.changeCount)
    }
  }
  @Published var bitRateMbps: Int {
    didSet {
      UserDefaults.standard.set(bitRateMbps, forKey: "hevcBitrateMbps")
      let settings = videoSettings
      sendControl(.setCompression(
        settings.compression, bitRateMbps: settings.bitRateMbps,
        maximumInFlight: settings.maximumInFlight))
    }
  }

  /// Receives decoded frames; the screen view installs its layer here.
  let frameSink = FrameSink()
  /// The screen view, for commands such as resetting the zoom.
  weak var screenView: RemoteScreenView?
  @Published var keyboardVisible = false {
    didSet {
      guard oldValue != keyboardVisible, !keyboardVisible else { return }
      releaseLatchedModifiers()
      screenView?.becomeFirstResponder()
    }
  }

  private struct State {
    var generation: UInt64 = 0
    var socket: SocketTransport?
    var connection: RecordConnection?
    var approval: DispatchSemaphore?
    var approvalResult = false
    var pendingMove: InputEvent?
    var moveScheduled = false
  }

  private let state = Mutex(State())
  private let browser = PeerBrowser()
  private let audioPlayer = AudioPlayer()
  private let pasteboard = MobilePasteboard()
  private var clipboardState = ClipboardSyncState()
  private let connectionQueue = DispatchQueue(label: "com.mtkg.macRemote.mobile.connection")
  private let sendQueue = DispatchQueue(label: "com.mtkg.macRemote.mobile.send")
  private let heartbeatQueue = DispatchQueue(label: "com.mtkg.macRemote.mobile.heartbeat")
  private let logger = Logger(subsystem: "com.mtkg.macRemote.mobile", category: "session")
  private let identityService = "com.mtkg.macRemote.identity"
  private let peerService = "com.mtkg.macRemote.peer"
  /// The peer to reconnect to when the app returns to the foreground.
  private var resumePeerKey: Data?

  init() {
    let defaults = UserDefaults.standard
    audioEnabled = defaults.object(forKey: "audioSharingEnabled") as? Bool ?? true
    clipboardEnabled = defaults.object(forKey: "clipboardSharingEnabled") as? Bool ?? true
    let savedBitRate = defaults.object(forKey: "hevcBitrateMbps") as? Int ?? 0
    bitRateMbps = [0, 20, 50, 100].contains(savedBitRate) ? savedBitRate : 0
    audioPlayer.setEnabled(audioEnabled)
    browser.onChange = { [weak self] peers in
      guard let self else { return }
      self.peers = peers.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
      self.resumeIfPossible()
    }
  }

  var isConnected: Bool { if case .connected = phase { true } else { false } }

  // MARK: - Lifecycle

  func startBrowsing() { browser.start() }

  /// Leaving the foreground ends the session; it comes back when the app is active again.
  func enterBackground() {
    if case .idle = phase {
      browser.stop()
      return
    }
    resumePeerKey = currentPeerKey
    disconnect()
    browser.stop()
  }

  func enterForeground() {
    browser.start()
    resumeIfPossible()
  }

  private var currentPeerKey: Data?

  private func resumeIfPossible() {
    guard case .idle = phase, let key = resumePeerKey,
      let peer = peers.first(where: { $0.record.key == key && $0.canConnect })
    else { return }
    resumePeerKey = nil
    connect(to: peer)
  }

  // MARK: - Connecting

  /// A Mac in another session that the user tapped; the list asks before taking it over.
  @Published var pendingTakeover: MobilePeer?

  /// Connects, or asks first when that ends the Mac's current session.
  func requestConnection(to peer: MobilePeer) {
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

  func connect(to peer: MobilePeer, allowTakeover: Bool = false) {
    let takeover = !peer.canConnect && allowTakeover && peer.canTakeOver
    guard case .idle = phase, peer.canConnect || takeover else { return }
    let generation = state.withLock { state -> UInt64 in
      state.generation &+= 1
      return state.generation
    }
    let request: DisplayRequest
    do {
      request = try Self.displayRequest()
    } catch {
      status = "画面サイズを取得できませんでした"
      return
    }
    phase = .connecting(peer.name)
    status = nil
    transitioning = true
    displays = []
    selectedDisplay = nil
    stream = nil
    currentPeerKey = peer.record.key
    currentPeer = peer
    sentRequest = request
    let videoSettings = self.videoSettings
    let audioEnabled = self.audioEnabled
    connectionQueue.async { [weak self] in
      self?.run(peer: peer, request: request, generation: generation,
                videoSettings: videoSettings, audioEnabled: audioEnabled, takeover: takeover)
    }
  }

  func disconnect() {
    let closing: (SocketTransport?, RecordConnection?)? = state.withLock { state in
      guard state.socket != nil || state.approval != nil else { return nil }
      state.generation &+= 1
      let result = (state.socket, state.connection)
      state.socket = nil
      state.connection = nil
      state.approval?.signal()
      state.approval = nil
      state.approvalResult = false
      return result
    }
    finishSession(error: nil)
    guard let (socket, connection) = closing else { return }
    sendQueue.async {
      if let connection { try? connection.send(.control, ControlMessage.bye("user").encoded) }
      socket?.close()
    }
  }

  func resolveApproval(_ approved: Bool) {
    state.withLock { state in
      state.approvalResult = approved
      state.approval?.signal()
      state.approval = nil
    }
    approvalSAS = nil
  }

  private var videoSettings: InitialVideoSettings {
    (try? InitialVideoSettings(
      compression: .hevc, bitRateMbps: UInt32(bitRateMbps), maximumInFlight: 3)) ?? .fallback
  }

  private func isCurrent(_ generation: UInt64) -> Bool {
    state.withLock { $0.generation == generation }
  }

  private func run(
    peer: MobilePeer, request: DisplayRequest, generation: UInt64,
    videoSettings: InitialVideoSettings, audioEnabled: Bool, takeover: Bool
  ) {
    var socket: SocketTransport?
    do {
      let connected = try SocketTransport.connect(
        host: peer.record.address, port: Discovery.tcpPort,
        interface: LinkInterface(name: peer.interfaceName), timeout: 5)
      socket = connected
      let installed = state.withLock { state -> Bool in
        guard state.generation == generation else { return false }
        state.socket = connected
        return true
      }
      guard installed else {
        connected.close()
        return
      }
      let identity = try loadIdentity()
      let (connection, _) = try Pairing.authenticate(
        socket: connected, identity: identity, role: "main",
        approve: { [weak self] sas in
          self?.requestApproval(sas, socket: connected, generation: generation) ?? false
        },
        peerNameForKey: { _ in peer.name },
        expectedPeerKey: peer.record.key,
        service: peerService,
        identityStore: IdentityStoreProvider.current)
      let ready = state.withLock { state -> Bool in
        guard state.generation == generation else { return false }
        state.connection = connection
        return true
      }
      guard ready else {
        connected.close()
        return
      }
      if takeover {
        // Asks the Mac to end its current session before this one starts.
        try connection.send(.control, ControlMessage.takeover.encoded)
      }
      try connection.send(.control, ControlMessage.displayRequest(request).encoded)
      DispatchQueue.main.async { [weak self] in
        guard let self, self.isCurrent(generation) else { return }
        self.phase = .connected(peer.name)
        self.beginForegroundSession()
      }
      try receive(
        connection: connection, socket: connected, generation: generation,
        videoSettings: videoSettings, audioEnabled: audioEnabled)
    } catch {
      socket?.close()
      logger.error("session ended error=\(String(describing: error), privacy: .public)")
      let wasCurrent = state.withLock { state -> Bool in
        guard state.generation == generation else { return false }
        state.generation &+= 1
        state.socket = nil
        state.connection = nil
        return true
      }
      guard wasCurrent else { return }
      DispatchQueue.main.async { [weak self] in self?.finishSession(error: error) }
    }
  }

  private func requestApproval(_ sas: String, socket: SocketTransport, generation: UInt64) -> Bool {
    let semaphore = DispatchSemaphore(value: 0)
    let registered = state.withLock { state -> Bool in
      guard state.generation == generation, state.approval == nil else { return false }
      state.approval = semaphore
      state.approvalResult = false
      return true
    }
    guard registered else { return false }
    DispatchQueue.main.async { [weak self] in
      guard let self, self.isCurrent(generation) else { return }
      self.approvalSAS = sas
    }
    let deadline = DispatchTime.now() + 60
    var signaled = false
    while DispatchTime.now() < deadline {
      if semaphore.wait(timeout: .now() + 1) == .success {
        signaled = true
        break
      }
      if socket.isPeerDisconnected() { break }
    }
    let approved = state.withLock { state -> Bool in
      if state.approval === semaphore { state.approval = nil }
      return signaled && state.generation == generation && state.approvalResult
    }
    DispatchQueue.main.async { [weak self] in self?.approvalSAS = nil }
    return approved
  }

  private func loadIdentity() throws -> HandshakeIdentity {
    let store = IdentityStoreProvider.current
    if let raw = try store.load(service: identityService),
      let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: raw)
    {
      return HandshakeIdentity(privateKey: key)
    }
    let key = Curve25519.KeyAgreement.PrivateKey()
    try store.save(key.rawRepresentation, service: identityService)
    return HandshakeIdentity(privateKey: key)
  }

  /// The virtual display size: the screen's pixels in landscape at Retina scale.
  /// The virtual display size at Retina scale.
  ///
  /// iPad follows its window, which iPadOS 26 lets the user resize. iPhone always asks for its
  /// screen in landscape, so turning the phone does not reshape the Mac's display.
  static func displayRequest(windowSize: CGSize? = nil) throws -> DisplayRequest {
    guard let scene = UIApplication.shared.connectedScenes
      .compactMap({ $0 as? UIWindowScene }).first
    else { throw RemoteError.invalidRecord }
    let screen = scene.screen
    let refresh = UInt16(min(60, max(30, screen.maximumFramesPerSecond)))
    if scene.traitCollection.userInterfaceIdiom == .pad {
      let size = windowSize ?? scene.effectiveGeometry.coordinateSpace.bounds.size
      let width = UInt32(min(4096, max(640, size.width.rounded(.down))))
      let height = UInt32(min(4096, max(480, size.height.rounded(.down))))
      return try DisplayRequest(width: width * 2, height: height * 2, scale: 2, refreshRate: refresh)
    }
    let native = screen.nativeBounds.size
    let longSide = UInt32(max(native.width, native.height)) / 2
    let shortSide = UInt32(min(native.width, native.height)) / 2
    return try DisplayRequest(
      width: longSide * 2, height: shortSide * 2, scale: 2, refreshRate: refresh)
  }

  // MARK: - Window size

  private var currentPeer: MobilePeer?
  private var sentRequest: DisplayRequest?
  private var pendingResize: DispatchWorkItem?

  /// Asks Secondary for a virtual display that fits the resized window, once resizing settles.
  func windowSizeChanged(_ size: CGSize) {
    guard isConnected, currentPeer?.record.acceptsDisplayResize == true,
      let request = try? Self.displayRequest(windowSize: size)
    else { return }
    pendingResize?.cancel()
    let work = DispatchWorkItem { [weak self] in
      guard let self, self.isConnected, request != self.sentRequest else { return }
      self.sentRequest = request
      if self.selectedDisplay == .virtual { self.transitioning = true }
      self.sendControl(.displayRequest(request))
    }
    pendingResize = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
  }

  // MARK: - Session on the main thread

  private func beginForegroundSession() {
    UIApplication.shared.isIdleTimerDisabled = true
    try? AVAudioSession.sharedInstance().setCategory(.playback, options: [.mixWithOthers])
    try? AVAudioSession.sharedInstance().setActive(true)
    // The iOS pasteboard is never read in the background: every read of another app's or
    // device's copy asks the user for permission. Text goes to the Mac only through the paste
    // button, which grants access without asking.
    clipboardState.begin(changeCount: pasteboard.changeCount)
  }

  private func finishSession(error: Error?) {
    clipboardState = ClipboardSyncState()
    audioPlayer.stop()
    frameSink.clear()
    UIApplication.shared.isIdleTimerDisabled = false
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    approvalSAS = nil
    latchedModifiers = []
    keyboardVisible = false
    pendingResize?.cancel()
    pendingResize = nil
    currentPeer = nil
    sentRequest = nil
    phase = .idle
    stream = nil
    displays = []
    selectedDisplay = nil
    transitioning = false
    if let error {
      status = Self.message(for: error)
    }
  }

  /// The Mac ended this session because another device took it over.
  private struct TakenOver: Error {}

  private static func message(for error: Error) -> String {
    if error is TakenOver {
      return "ほかの機器が接続したため切断されました"
    }
    if (error as? RemoteError) == .peerRequestedDisconnect {
      return "Mac が接続を終了しました"
    }
    if (error as? RemoteError) == .authenticationFailed {
      return "ペアリングが承認されませんでした"
    }
    if (error as? RemoteError) == .versionMismatch {
      return "Mac の macRemote とバージョンが合いません"
    }
    return "接続が切れました: \(error.localizedDescription)"
  }

  /// Puts text on the Mac's clipboard; called from the paste button.
  func sendClipboard(_ text: String) {
    guard isConnected, !text.isEmpty else { return }
    guard let message = clipboardState.outgoing(text) else {
      status = "クリップボードが大きすぎるため送りませんでした"
      return
    }
    send { connection in try connection.send(.clipboard, message.encoded) }
    status = "Mac のクリップボードに送りました"
  }

  // MARK: - Receiving

  private func receive(
    connection: RecordConnection, socket: SocketTransport, generation: UInt64,
    videoSettings: InitialVideoSettings, audioEnabled: Bool
  ) throws {
    // Wi-Fi stalls longer than a cable, so allow a longer silence than the Mac does.
    let heartbeat = Mutex(HeartbeatTracker(
      timeoutNanoseconds: 6_000_000_000, clock: { DispatchTime.now().uptimeNanoseconds }))
    let timer = DispatchSource.makeTimerSource(queue: heartbeatQueue)
    timer.schedule(deadline: .now() + 1, repeating: 1)
    timer.setEventHandler { [weak self] in
      guard let self, self.isCurrent(generation) else { return }
      if heartbeat.withLock({ $0.isTimedOut() }) {
        socket.close()
        return
      }
      self.sendQueue.async {
        do {
          try connection.send(
            .control, ControlMessage.ping(DispatchTime.now().uptimeNanoseconds).encoded)
        } catch {
          socket.close()
        }
      }
    }
    timer.resume()
    defer { timer.cancel() }

    var decoder: HEVCDecoder?
    var activeStream: StreamStart?
    var fragments: [Data] = []
    var frame: UInt32?
    var discardFrame: UInt32?
    var nextIndex: UInt16 = 0
    var keyframe = false
    var captureTime: UInt64 = 0
    var recovery = HEVCRecoveryState()
    var receivedInitialList = false
    let acknowledge: (UInt32) -> Void = { [weak self] frame in
      self?.sendQueue.async { try? connection.send(.control, ControlMessage.frameAck(frame).encoded) }
    }
    let sendKeyframeRequest: () -> Void = { [weak self] in
      self?.sendQueue.async { try? connection.send(.control, ControlMessage.requestKeyframe.encoded) }
    }
    defer { decoder?.invalidate() }

    while isCurrent(generation) {
      let (channel, payload) = try connection.receive()
      heartbeat.withLock { $0.received() }
      switch channel {
      case .clipboard:
        let message = try ClipboardMessage.decode(payload)
        DispatchQueue.main.async { [weak self] in
          guard let self, self.isCurrent(generation) else { return }
          _ = try? self.clipboardState.receive(
            message, pasteboard: self.pasteboard, enabled: self.clipboardEnabled)
        }
      case .control:
        switch try ControlMessage.decode(payload) {
        case .ping(let value):
          sendQueue.async { try? connection.send(.control, ControlMessage.pong(value).encoded) }
        case .pong, .inputApplied, .videoStatistics:
          break
        case .streamStart(let start):
          heartbeat.withLock { $0.start() }
          guard start.compression == .hevc else { throw RemoteError.invalidRecord }
          decoder?.invalidate()
          decoder = HEVCDecoder(width: Int(start.width), height: Int(start.height))
          activeStream = start
          fragments.removeAll()
          frame = nil
          discardFrame = nil
          recovery.reset()
          DispatchQueue.main.async { [weak self] in
            guard let self, self.isCurrent(generation) else { return }
            self.stream = start
            self.transitioning = false
          }
        case .notice(let notice):
          DispatchQueue.main.async { [weak self] in
            guard let self, self.isCurrent(generation) else { return }
            self.status = Self.noticeText(notice.key)
          }
        case .displayList(let list):
          let isInitial = !receivedInitialList
          receivedInitialList = true
          let current = DispatchQueue.main.sync { self.selectedDisplay }
          let decision = DisplayNegotiation.decision(
            list: list, previous: Self.savedPreference(), current: current,
            isInitial: isInitial)
          DispatchQueue.main.async { [weak self] in
            guard let self, self.isCurrent(generation) else { return }
            self.displays = list.displays
            self.selectedDisplay = decision.selection
            if decision.shouldSend { self.transitioning = true }
            Self.savePreference(decision.selection, list: list)
          }
          try sendQueue.sync {
            try DisplayNegotiation.send(
              decision, over: connection, videoSettings: videoSettings,
              audioEnabled: isInitial ? audioEnabled : nil)
          }
        case .bye(let reason):
          if reason == ControlMessage.takeoverByeReason { throw TakenOver() }
          throw RemoteError.peerRequestedDisconnect
        default:
          throw RemoteError.invalidRecord
        }
      case .video:
        guard let stream = activeStream else { throw RemoteError.invalidRecord }
        let fragment = try HEVCVideoFragment.decode(payload)
        if fragment.index == 0 {
          if let incomplete = frame, incomplete != fragment.frame {
            acknowledge(incomplete)
            if recovery.markAwaitingKeyframe() { sendKeyframeRequest() }
          }
          fragments.removeAll(keepingCapacity: true)
          discardFrame = nil
          frame = fragment.frame
          nextIndex = 0
          keyframe = fragment.isKeyframe
          captureTime = fragment.captureTimeNanoseconds
          switch recovery.begin(
            frame: fragment.frame, isKeyframe: fragment.isKeyframe,
            requestKeyframe: sendKeyframeRequest)
          {
          case .decode:
            break
          case .resetAndDecode:
            decoder?.invalidate()
            decoder = HEVCDecoder(width: Int(stream.width), height: Int(stream.height))
          case .discardAndRequestKeyframe, .discard:
            discardFrame = fragment.frame
          case .reject:
            throw RemoteError.invalidRecord
          }
        }
        let assembled = fragments.reduce(0) { $0 + $1.count }
        guard frame == fragment.frame, fragment.index == nextIndex,
          fragment.isKeyframe == keyframe, fragment.captureTimeNanoseconds == captureTime,
          nextIndex < 64, fragment.bytes.count <= 64 * 1024 * 1024 - assembled
        else { throw RemoteError.invalidRecord }
        fragments.append(fragment.bytes)
        nextIndex &+= 1
        guard fragment.isLast else { continue }
        defer {
          frame = nil
          fragments.removeAll(keepingCapacity: true)
        }
        if discardFrame == fragment.frame {
          discardFrame = nil
          acknowledge(fragment.frame)
          continue
        }
        let encoded = fragments.reduce(into: Data()) { $0.append($1) }
        guard let decoder, let decoded = try? decoder.decode(encoded, isKeyframe: keyframe) else {
          acknowledge(fragment.frame)
          if recovery.markAwaitingKeyframe() { sendKeyframeRequest() }
          continue
        }
        recovery.didDecode(frame: fragment.frame)
        let frameNumber = fragment.frame
        frameSink.display(decoded.pixelBuffer) { acknowledge(frameNumber) }
      case .audio:
        audioPlayer.enqueue(try AudioPacket.decode(payload))
      default:
        throw RemoteError.invalidRecord
      }
    }
  }

  private static func noticeText(_ key: String) -> String {
    switch key {
    case "キーとマウスの操作の許可が必要です", "画面収録の許可が必要です",
      "キーとマウスの操作の許可が有効です", "画面一覧の取得に失敗しました",
      "仮想ディスプレイを作成できないためメイン画面に切り替えます",
      "選択した画面が見つからないためメイン画面に切り替えました":
      "Mac: \(key)"
    default:
      "Mac から通知を受信しました"
    }
  }

  // MARK: - Display selection

  func selectDisplay(_ selection: DisplaySelection) {
    guard isConnected, let list = try? DisplayList(displays: displays) else { return }
    let valid = DisplaySelectionResolver.valid(selection, in: list)
    guard valid != selectedDisplay else { return }
    selectedDisplay = valid
    transitioning = true
    Self.savePreference(valid, list: list)
    let settings = videoSettings
    send { connection in
      try connection.send(
        .input, InputEvent.allKeysUp(timestamp: DispatchTime.now().uptimeNanoseconds).encoded)
      try connection.send(.control, ControlMessage.setCompression(
        settings.compression, bitRateMbps: settings.bitRateMbps,
        maximumInFlight: settings.maximumInFlight).encoded)
      try connection.send(.control, ControlMessage.selectDisplay(valid).encoded)
    }
  }

  private static func savePreference(_ selection: DisplaySelection, list: DisplayList) {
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
      defaults.set(Int(width), forKey: "lastDisplayWidth")
      defaults.set(Int(height), forKey: "lastDisplayHeight")
    }
  }

  private static func savedPreference() -> DisplayPreference? {
    let defaults = UserDefaults.standard
    // The last physical screen is kept even after the virtual display was chosen.
    guard let name = defaults.string(forKey: "lastDisplayName"),
      let width = UInt32(exactly: defaults.integer(forKey: "lastDisplayWidth")),
      let height = UInt32(exactly: defaults.integer(forKey: "lastDisplayHeight"))
    else { return nil }
    return .physical(name: name, pixelWidth: width, pixelHeight: height)
  }

  // MARK: - Sending

  /// Sends an input event; consecutive pointer moves collapse into the latest one.
  func send(_ event: InputEvent) {
    guard isConnected, !transitioning else { return }
    if case .pointer(_, .move, _, _, _, _) = event {
      let schedule = state.withLock { state -> Bool in
        state.pendingMove = event
        defer { state.moveScheduled = true }
        return !state.moveScheduled
      }
      if schedule { send { [weak self] connection in try self?.flushMove(connection) } }
      return
    }
    send { [weak self] connection in
      try self?.flushMove(connection)
      try connection.send(.input, event.encoded)
    }
  }

  // MARK: - On-screen keys

  /// Modifiers held down from the on-screen key bar until the next key or click.
  @Published private(set) var latchedModifiers: [UInt16] = []

  var latchedFlags: UInt64 {
    latchedModifiers.reduce(0) { $0 | (MacKeyCode.modifierFlag(for: $1) ?? 0) }
  }

  func toggleModifier(_ code: UInt16) {
    let timestamp = DispatchTime.now().uptimeNanoseconds
    if let index = latchedModifiers.firstIndex(of: code) {
      latchedModifiers.remove(at: index)
      send(.flagsChanged(timestamp: timestamp, code: code, isDown: false, flags: latchedFlags))
    } else {
      latchedModifiers.append(code)
      send(.flagsChanged(timestamp: timestamp, code: code, isDown: true, flags: latchedFlags))
    }
  }

  func releaseLatchedModifiers() {
    while let code = latchedModifiers.popLast() {
      send(.flagsChanged(
        timestamp: DispatchTime.now().uptimeNanoseconds, code: code, isDown: false,
        flags: latchedFlags))
    }
  }

  /// Presses and releases one key with the latched modifiers.
  func typeKey(_ code: UInt16, extraFlags: UInt64 = 0) {
    let flags = latchedFlags | extraFlags
    let timestamp = DispatchTime.now().uptimeNanoseconds
    send(.key(timestamp: timestamp, code: code, isDown: true, flags: flags, isRepeat: false))
    send(.key(timestamp: timestamp, code: code, isDown: false, flags: flags, isRepeat: false))
    releaseLatchedModifiers()
  }

  /// Types text from the software keyboard; with a modifier latched, one character is a shortcut.
  func typeText(_ text: String) {
    if !latchedModifiers.isEmpty, text.count == 1, let character = text.first,
      let key = MacKeyCode.key(for: character)
    {
      typeKey(key.code, extraFlags: key.shift ? MacKeyCode.Flag.shift : 0)
      return
    }
    for event in InputEvent.textEvents(text, timestamp: DispatchTime.now().uptimeNanoseconds) {
      send(event)
    }
    releaseLatchedModifiers()
  }

  private func flushMove(_ connection: RecordConnection) throws {
    let move = state.withLock { state -> InputEvent? in
      state.moveScheduled = false
      defer { state.pendingMove = nil }
      return state.pendingMove
    }
    if let move { try connection.send(.input, move.encoded) }
  }

  private func sendControl(_ message: ControlMessage) {
    guard isConnected else { return }
    send { connection in try connection.send(.control, message.encoded) }
  }

  private func send(_ body: @escaping (RecordConnection) throws -> Void) {
    let current = state.withLock { ($0.connection, $0.socket) }
    guard let connection = current.0 else { return }
    let socket = current.1
    sendQueue.async {
      do { try body(connection) } catch { socket?.close() }
    }
  }
}

/// Bridges UIPasteboard to the shared clipboard sync logic. Only plain text is shared.
final class MobilePasteboard: ClipboardPasteboard {
  private let pasteboard = UIPasteboard.general

  var changeCount: Int { pasteboard.changeCount }

  func readText() -> String? { pasteboard.hasStrings ? pasteboard.string : nil }

  func containsType(_ type: String) -> Bool { pasteboard.contains(pasteboardTypes: [type]) }

  @discardableResult
  func writeText(_ text: String) -> Int {
    pasteboard.string = text
    return pasteboard.changeCount
  }
}
