import CryptoKit
import Darwin
import Foundation
import MacRemoteCore

private let identityService = "com.mtkg.macRemote.identity"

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
  if let bytes = try IdentityStore.load(service: identityService) {
    let privateKey = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: bytes)
    return HandshakeIdentity(privateKey: privateKey)
  }
  let identity = HandshakeIdentity()
  try IdentityStore.save(identity.staticPrivate.rawRepresentation, service: identityService)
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
      peerNameForKey: { peerNames.name(for: $0) })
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

private func runSecondary(interface: LinkInterface) throws {
  let identity = try loadIdentity()
  let listener = try TCPListener(interface: interface)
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
    try? Discovery.broadcast(data, interface: interface)
  }
  beaconTimer.resume()
  defer { beaconTimer.cancel() }

  let beaconListener = try BeaconListener(interface: interface, ownKey: identity.publicKey)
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

  print("secondary 待受中 (\(interface.name), \(Discovery.tcpPort))。Ctrl-C で終了")
  while true {
    do {
      let socket = try listener.accept()
      do {
        try runSecondaryConnection(
          socket, identity: identity, peerNames: peerNames, interface: interface)
      } catch {
        fputs("connection ended: \(error)\n", stderr)
      }
      socket.close()
    } catch {
      fputs("accept retry: \(error)\n", stderr)
      Thread.sleep(forTimeInterval: 0.1)
    }
  }
}

private func runMain(interface: LinkInterface, arguments: [String]) throws {
  let identity = try loadIdentity()
  let requestedName = arguments.firstIndex(of: "--peer").flatMap { index in
    index + 1 < arguments.count ? arguments[index + 1] : nil
  }
  print("\(interface.name) で peer を検索中…")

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
    try? Discovery.broadcast(data, interface: interface)
  }
  beaconTimer.resume()
  let peers = try Discovery.receive(interface: interface, timeout: 4, ownKey: identity.publicKey)
  beaconTimer.cancel()

  guard
    let (peer, host) = peers.first(where: {
      $0.0.role == "secondary" && $0.0.ready
        && (requestedName == nil || $0.0.name == requestedName)
    })
  else {
    throw NSError(
      domain: "mrprobe", code: 1,
      userInfo: [
        NSLocalizedDescriptionKey:
          "相手が見つかりません (使用インターフェース: \(interface.name)。変更するには --interface NAME を指定してください)"
      ])
  }
  guard peer.proto == protocolVersion else {
    throw RemoteError.versionMismatch
  }

  guard let expectedPeerKey = Data(base64Encoded: peer.key) else {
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
    expectedPeerKey: expectedPeerKey)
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
    "usage: mrprobe [--interface NAME] secondary | main [--peer NAME] [--throughput 1024] | forget\n",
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
    let interface = LinkInterface(name: parsed.interfaceName)
    try interface.validate()
    try runSecondary(interface: interface)
  case "main":
    let interface = LinkInterface(name: parsed.interfaceName)
    try interface.validate()
    try runMain(interface: interface, arguments: parsed.options)
  case "forget":
    try Pairing.forget()
    print("ペアリングを削除しました")
  default:
    printUsage()
    exit(2)
  }
} catch {
  fputs("mrprobe: \(error)\n", stderr)
  exit(1)
}
