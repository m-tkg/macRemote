import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import MacRemoteCore
import MacRemoteVirtualDisplay

private let identityService = "com.mtkg.macRemote.identity"
private let identityStore = IdentityStoreProvider.current
private final class SignalState {
  private let lock = NSLock()
  private let semaphore = DispatchSemaphore(value: 0)
  private var signaled = false

  var isSignaled: Bool {
    lock.lock()
    defer { lock.unlock() }
    return signaled
  }

  func markSignaled() {
    lock.lock()
    signaled = true
    lock.unlock()
    semaphore.signal()
  }

  func wait(until deadline: Date) -> Bool {
    while Date() < deadline {
      if semaphore.wait(timeout: .now() + 0.1) == .success { return true }
    }
    return false
  }
}

private final class SignalWaiter {
  private let state = SignalState()
  private var sources: [DispatchSourceSignal] = []

  init(signals: [Int32]) {
    let state = self.state
    sources = signals.map { signalNumber in
      signal(signalNumber, SIG_IGN)
      let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .global())
      source.setEventHandler { state.markSignaled() }
      source.resume()
      return source
    }
  }

  deinit {
    for source in sources { source.cancel() }
  }

  func waitForSignal(until deadline: Date) -> Bool {
    state.wait(until: deadline)
  }

  var isSignaled: Bool { state.isSignaled }
}

private func printDisplayInfo(_ stage: String, displayID: CGDirectDisplayID) {
  let bounds = CGDisplayBounds(displayID)
  print(
    "\(stage): id=\(displayID) origin=(\(Int(bounds.origin.x)),\(Int(bounds.origin.y))) "
      + "size=\(Int(bounds.width))x\(Int(bounds.height)) "
      + "pixels=\(CGDisplayPixelsWide(displayID))x\(CGDisplayPixelsHigh(displayID))")
}

private func runVirtualDisplay(_ arguments: [String]) throws {
  guard arguments.count == 4, let width = UInt32(arguments[0]),
    let height = UInt32(arguments[1]), let scale = UInt8(arguments[2]),
    let refresh = UInt16(arguments[3])
  else { throw RemoteError.invalidRecord }
  let request = try DisplayRequest(width: width, height: height, scale: scale, refreshRate: refresh)
  let signalWaiter = SignalWaiter(signals: [SIGINT, SIGTERM])
  let originalMain = CGMainDisplayID()
  var activeDisplay: VirtualDisplay?
  var virtualDisplayID: CGDirectDisplayID?
  defer {
    if let virtualDisplayID {
      printDisplayInfo("destroying", displayID: virtualDisplayID)
      activeDisplay?.destroy()
    }
    activeDisplay = nil
    if let virtualDisplayID {
      printDisplayInfo("destroyed", displayID: virtualDisplayID)
    }
    printDisplayInfo("restored", displayID: originalMain)
    if CGMainDisplayID() != originalMain {
      fputs("failed to restore main display \(originalMain)\n", stderr)
    }
  }
  activeDisplay = try VirtualDisplay(
    request: request, onTermination: { print("virtual display termination handler ran") },
    isCancelled: { signalWaiter.isSignaled })
  guard let displayID = activeDisplay?.displayID else {
    throw VirtualDisplayError.creationFailed
  }
  virtualDisplayID = displayID
  printDisplayInfo("created", displayID: displayID)
  let deadline = Date().addingTimeInterval(5)
  var appeared = false
  while Date() < deadline {
    var count: UInt32 = 0
    _ = CGGetActiveDisplayList(0, nil, &count)
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    if CGGetActiveDisplayList(count, &ids, &count) == .success,
      ids.contains(displayID)
    {
      appeared = true
      break
    }
    if signalWaiter.waitForSignal(until: Date().addingTimeInterval(0.1)) { return }
  }
  guard appeared else { throw VirtualDisplayError.activeDisplayTimeout }
  printDisplayInfo("listed", displayID: displayID)
  guard CGMainDisplayID() == displayID else {
    throw VirtualDisplayError.mainDisplayNotSelected
  }
  printDisplayInfo("main", displayID: CGMainDisplayID())
  let stop = Date().addingTimeInterval(5)
  _ = signalWaiter.waitForSignal(until: stop)
}

private final class PeerNameCache {
  private let lock = NSLock()
  private var namesByPublicKey: [Data: String] = [:]

  func update(publicKey: Data, name: String) {
    lock.lock()
    defer { lock.unlock() }
    namesByPublicKey[publicKey] = name
  }

  func name(for publicKey: Data) -> String? {
    lock.lock()
    defer { lock.unlock() }
    return namesByPublicKey[publicKey]
  }
}

private func loadIdentity() throws -> HandshakeIdentity {
  if let bytes = try identityStore.load(service: identityService) {
    let privateKey = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: bytes)
    return HandshakeIdentity(privateKey: privateKey)
  }
  let identity = HandshakeIdentity()
  try identityStore.save(identity.staticPrivate.rawRepresentation, service: identityService)
  return identity
}

private func approveSAS(_ sas: String) -> Bool {
  print("SAS: \(sas). 相手と一致しますか？ [y/N] ", terminator: "")
  return readLine()?.lowercased() == "y"
}

private func connectionErrorMessage(_ error: Error) -> String {
  if let cryptoError = error as? CryptoKitError {
    switch cryptoError {
    case .authenticationFailure:
      return "暗号データの検証に失敗しました（鍵が一致しないか、データが改ざんされています）"
    default:
      return "暗号処理に失敗しました（\(cryptoError)）"
    }
  }
  if let remoteError = error as? RemoteError {
    switch remoteError {
    case .authenticationFailed: return "認証に失敗しました"
    case .invalidHello: return "相手から不正な接続情報を受信しました"
    case .invalidRecord: return "不正な通信データを受信しました"
    case .invalidBeacon: return "相手のビーコンが不正です"
    case .versionMismatch: return "相手のプロトコルバージョンが一致しません"
    }
  }
  let nsError = error as NSError
  if nsError.domain == NSOSStatusErrorDomain {
    return "キーチェーンにアクセスできませんでした（OSStatus \(nsError.code)）"
  }
  if nsError.domain == NSPOSIXErrorDomain {
    switch Int32(nsError.code) {
    case ECONNRESET, ECONNABORTED, EPIPE: return "相手が接続を閉じました"
    case ETIMEDOUT: return "接続がタイムアウトしました"
    case ENETUNREACH, EHOSTUNREACH: return "ネットワークに接続できません"
    default: return "通信エラー (\(nsError.localizedDescription))"
    }
  }
  return error.localizedDescription
}

private func displayByeReason(_ reason: String) -> String {
  let sanitized = String(
    String.UnicodeScalarView(
      reason.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : $0 }))
  let normalized = sanitized.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
  return normalized.isEmpty ? "なし" : normalized
}

private func runSecondaryConnection(
  _ socket: SocketTransport,
  identity: HandshakeIdentity,
  peerNames: PeerNameCache,
  interface: LinkInterface
) throws {
  print("\(socket.remoteAddress ?? "相手") から接続")
  do {
    let (connection, sas) = try Pairing.authenticate(
      socket: socket,
      identity: identity,
      role: "secondary",
      approve: approveSAS,
      peerNameForKey: { peerNames.name(for: $0) },
      identityStore: identityStore)
    print("認証済み（SAS \(sas)）。Main からの計測を待っています")
    let reason = try connection.serveRequests()
    print(
      "接続終了（理由: \(displayByeReason(reason))）。次の接続を待っています (\(interface.name), \(Discovery.tcpPort))"
    )
  } catch {
    print(
      "接続が切れました: \(connectionErrorMessage(error))。次の接続を待っています (\(interface.name), \(Discovery.tcpPort))"
    )
    throw error
  }
}

private func runSecondary(interfaces: [LinkInterface]) throws {
  let identity = try loadIdentity()
  let listeners = try interfaces.map { (interface: $0, listener: try TCPListener(interface: $0)) }
  let peerNames = PeerNameCache()
  let beaconQueue = DispatchQueue(label: "mrprobe.secondary.beacon")
  let beaconTimer = DispatchSource.makeTimerSource(queue: beaconQueue)
  beaconTimer.schedule(deadline: .now(), repeating: 1)
  beaconTimer.setEventHandler {
    guard
      let data = try? Discovery.beaconData(
        role: "secondary",
        name: Host.current().localizedName ?? "Mac",
        key: identity.publicKey)
    else {
      return
    }
    for interface in interfaces { try? Discovery.broadcast(data, interface: interface) }
  }
  beaconTimer.resume()
  defer { beaconTimer.cancel() }

  let beaconListener = try BeaconListener(interfaces: interfaces, ownKey: identity.publicKey)
  DispatchQueue.global(qos: .utility).async {
    while true {
      do {
        guard let (beacon, _) = try beaconListener.receiveNext(timeout: 1) else {
          continue
        }
        guard beacon.role == "main", let key = Data(base64Encoded: beacon.key) else {
          continue
        }
        peerNames.update(publicKey: key, name: beacon.name)
      } catch {
        Thread.sleep(forTimeInterval: 0.1)
      }
    }
  }

  print("secondary 待受中 (\(interfaces.map(\.name).joined(separator: ", ")), \(Discovery.tcpPort))。Ctrl-C で終了")
  while true {
    for (interface, listener) in listeners {
      do {
        guard let socket = try listener.accept(timeout: 0.15) else { continue }
        do {
          try runSecondaryConnection(
            socket, identity: identity, peerNames: peerNames, interface: interface)
        } catch {
          fputs("connection ended: \(error)\n", stderr)
        }
        socket.close()
      } catch {
        fputs("accept retry (\(interface.name)): \(error)\n", stderr)
        Thread.sleep(forTimeInterval: 0.1)
      }
    }
  }
}

private func runMain(interfaces: [LinkInterface], arguments: [String]) throws {
  let identity = try loadIdentity()
  let requestedName = arguments.firstIndex(of: "--peer").flatMap { index in
    index + 1 < arguments.count ? arguments[index + 1] : nil
  }
  print("\(interfaces.map(\.name).joined(separator: ", ")) で peer を検索中…")

  let beaconQueue = DispatchQueue(label: "mrprobe.main.beacon")
  let beaconTimer = DispatchSource.makeTimerSource(queue: beaconQueue)
  beaconTimer.schedule(deadline: .now(), repeating: 1)
  beaconTimer.setEventHandler {
    guard
      let data = try? Discovery.beaconData(
        role: "main", name: Host.current().localizedName ?? "Mac", key: identity.publicKey)
    else {
      return
    }
    for interface in interfaces { try? Discovery.broadcast(data, interface: interface) }
  }
  beaconTimer.resume()
  let listener = try BeaconListener(interfaces: interfaces, ownKey: identity.publicKey)
  let deadline = ProcessInfo.processInfo.systemUptime + 4
  var peers: [(Beacon, String, String)] = []
  while ProcessInfo.processInfo.systemUptime < deadline {
    let remaining = deadline - ProcessInfo.processInfo.systemUptime
    if let peer = try listener.receiveNextWithInterface(timeout: remaining) { peers.append(peer) }
  }
  listener.close()
  beaconTimer.cancel()

  guard
    let (peer, host, interfaceName) = peers.first(where: {
      $0.0.role == "secondary" && $0.0.ready
        && (requestedName == nil || $0.0.name == requestedName)
    })
  else {
    throw NSError(
      domain: "mrprobe", code: 1,
      userInfo: [
        NSLocalizedDescriptionKey:
          "相手が見つかりません (使用インターフェース: \(interfaces.map(\.name).joined(separator: ", "))。変更するには --interface NAME を指定してください)"
      ])
  }
  guard peer.proto == protocolVersion else {
    throw RemoteError.versionMismatch
  }

  guard let expectedPeerKey = Data(base64Encoded: peer.key) else {
    throw RemoteError.invalidBeacon
  }
  guard let interface = interfaces.first(where: { $0.name == interfaceName }) else {
    throw RemoteError.invalidBeacon
  }
  let socket = try SocketTransport.connect(
    host: host, port: Discovery.tcpPort, interface: interface)
  defer { socket.close() }
  let (connection, sas) = try Pairing.authenticate(
    socket: socket,
    identity: identity,
    role: "main",
    approve: approveSAS,
    peerNameForKey: { $0 == expectedPeerKey ? peer.name : nil },
    expectedPeerKey: expectedPeerKey,
    identityStore: identityStore)
  print("接続済み SAS \(sas)")

  if let index = arguments.firstIndex(of: "--throughput") {
    let mebibytes = index + 1 < arguments.count ? Int(arguments[index + 1]) ?? 1024 : 1024
    guard mebibytes > 0 else {
      throw NSError(
        domain: "mrprobe", code: 2, userInfo: [NSLocalizedDescriptionKey: "invalid size"])
    }
    try measureThroughput(connection, mebibytes: mebibytes)
  } else {
    let summary = latencySummary(try connection.pingRoundTrips())
    print(String(format: "Ping RTT median %.3f ms, p95 %.3f ms", summary.median, summary.p95))
  }
  try connection.send(.control, ControlMessage.bye("done").encoded)
}

private func measureThroughput(_ connection: RecordConnection, mebibytes: Int) throws {
  let totalBytes = mebibytes * 1024 * 1024
  let chunk = Data(repeating: 0x5a, count: 1024 * 1024)
  let start = ProcessInfo.processInfo.systemUptime
  var remaining = totalBytes
  while remaining > 0 {
    let length = min(remaining, chunk.count)
    try connection.send(.video, chunk.prefix(length))
    remaining -= length
  }
  try connection.send(.control, ControlMessage.throughputEnd.encoded)
  let (channel, payload) = try connection.receive()
  guard channel == .control,
    case .throughputBytes(let receivedBytes) = try ControlMessage.decode(payload),
    receivedBytes == UInt64(totalBytes)
  else {
    throw RemoteError.invalidRecord
  }
  let elapsed = max(0.001, ProcessInfo.processInfo.systemUptime - start)
  print(String(format: "throughput %.3f Gbps", Double(receivedBytes) * 8 / elapsed / 1e9))
}

private func printUsage() {
  fputs(
    "usage: mrprobe [--interface NAME|auto] secondary | [--interface NAME|auto] main [--peer NAME] [--throughput 1024] | forget | vdisplay WIDTH HEIGHT SCALE HZ\n",
    stderr)
}

do {
  setvbuf(stdout, nil, _IOLBF, 0)
  let parsed = try ProbeArguments.parse(Array(CommandLine.arguments.dropFirst()))
  guard let command = parsed.command else {
    printUsage()
    exit(2)
  }
  switch command {
  case "secondary":
    try runSecondary(interfaces: resolveProbeInterfaces(parsed.interfaceName))
  case "main":
    try runMain(interfaces: resolveProbeInterfaces(parsed.interfaceName), arguments: parsed.options)
  case "forget":
    try Pairing.forget(identityStore: identityStore)
    print("ペアリングを削除しました")
  case "vdisplay":
    try runVirtualDisplay(parsed.options)
  default:
    printUsage()
    exit(2)
  }
} catch {
  fputs("mrprobe: \(error)\n", stderr)
  exit(1)
}

private func resolveProbeInterfaces(_ configuredName: String) throws -> [LinkInterface] {
  if configuredName.lowercased() == NetworkInterfaceSelection.automaticName {
    let candidates = NetworkInterfaceSelection.select(
      configuredName: NetworkInterfaceSelection.automaticName,
      from: LinkInterface.systemCandidates())
    guard !candidates.isEmpty else {
      throw NSError(domain: "mrprobe", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: NetworkInterfaceSelection.noCableMessage])
    }
    return candidates.map { candidate in
      LinkInterface(name: candidate.name,
        preferredIPv4Address: NetworkInterfaceSelection.preferredIPv4Address(
          for: candidate, configuredName: configuredName))
    }
  }
  let interface = LinkInterface(name: configuredName)
  try interface.validate()
  return [interface]
}
