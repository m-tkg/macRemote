import CryptoKit
import Darwin
import XCTest

@testable import MacRemoteCore

final class CoreTests: XCTestCase {

  private func hello(_ value: UInt8 = 1, proto: UInt16 = 1) throws -> Hello {
    try Hello(
      proto: proto, staticKey: Data(repeating: value, count: 32),
      ephemeralKey: Data(repeating: value + 1, count: 32),
      nonce: Data(repeating: value + 2, count: 32))
  }

  func testHKDFKnownInputMatchesManualExpansion() throws {
    let input = Data((0..<32).map(UInt8.init))
    let salt = Data((32..<64).map(UInt8.init))
    let info = Data("m2s".utf8)
    let prk = HMAC<SHA256>.authenticationCode(for: input, using: SymmetricKey(data: salt))
    var blockInput = info
    blockInput.append(1)
    let manual = Data(
      HMAC<SHA256>.authenticationCode(for: blockInput, using: SymmetricKey(data: prk)))
    let key = HKDF<SHA256>.deriveKey(
      inputKeyMaterial: SymmetricKey(data: input), salt: salt, info: info, outputByteCount: 32
    )
    let cryptoKit = key.withUnsafeBytes { Data(bytes: $0.baseAddress!, count: $0.count) }
    XCTAssertEqual(cryptoKit, manual)
  }

  func testHelloEncodingAndVersionMismatch() throws {
    let h = try hello()
    XCTAssertEqual(try Hello.decode(h.encoded()), h)
    XCTAssertNoThrow(try h.validateVersion())
    XCTAssertThrowsError(try hello(proto: 9).validateVersion())
    var padded = Data([0xff])
    padded.append(h.encoded())
    let slice = padded[1...]
    XCTAssertNotEqual(slice.startIndex, 0)
    XCTAssertEqual(try Hello.decode(slice), h)
  }

  func testSocketpairExchangesHello() throws {
    var fds = [Int32](repeating: -1, count: 2)
    XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
    let a = SocketTransport(fd: fds[0], interface: LinkInterface())
    let b = SocketTransport(fd: fds[1], interface: LinkInterface())
    let exp = expectation(description: "peer hello")
    DispatchQueue.global().async {
      do {
        try b.sendHello(try self.hello(8))
        exp.fulfill()
      } catch { XCTFail("\(error)") }
    }
    try a.sendHello(try hello())
    XCTAssertEqual(try a.receiveHello(), try hello(8))
    wait(for: [exp], timeout: 2)
    a.close()
    b.close()
  }

  func testHandshakeKeyAgreementSASAndStaticSubstitutionFailsConfirm() throws {
    let a = HandshakeIdentity()
    let b = HandshakeIdentity()
    let (ah, ae) = try a.makeHello()
    let (bh, be) = try b.makeHello()
    let ak = try a.derive(local: ah, localEphemeral: ae, remote: bh, role: "main")
    let bk = try b.derive(local: bh, localEphemeral: be, remote: ah, role: "secondary")
    XCTAssertEqual(ak.sas, bk.sas)
    XCTAssertEqual(ak.m2s, bk.m2s)
    XCTAssertEqual(ak.s2m, bk.s2m)
    let forged = try Hello(
      staticKey: HandshakeIdentity().publicKey, ephemeralKey: bh.ephemeralKey, nonce: bh.nonce)
    XCTAssertNotEqual(forged.staticKey, bh.staticKey, "static")
    XCTAssertNotEqual(forged.encoded(), bh.encoded(), "hello")
    let fk = try a.derive(local: ah, localEphemeral: ae, remote: forged, role: "main")
    XCTAssertNotEqual(fk.transcript, ak.transcript, "transcript")
    XCTAssertNotEqual(fk.m2s, ak.m2s, "key")
    let confirm = try RecordCipher(sendKey: ak.m2s, receiveKey: ak.m2s).seal(
      channel: .control, payload: ControlMessage.confirm.encoded)
    XCTAssertThrowsError(try RecordCipher(sendKey: fk.s2m, receiveKey: fk.m2s).open(confirm))
  }

  func testSocketpairHandshakeConfirmAndMutualApproval() throws {
    var fds = [Int32](repeating: -1, count: 2)
    XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
    let a = SocketTransport(fd: fds[0], interface: LinkInterface())
    let b = SocketTransport(fd: fds[1], interface: LinkInterface())
    let ia = HandshakeIdentity()
    let ib = HandshakeIdentity()
    let serviceA = "com.mtkg.macRemote.tests.a.\(UUID().uuidString)"
    let serviceB = "com.mtkg.macRemote.tests.b.\(UUID().uuidString)"
    defer {
      try? IdentityStore.delete(service: serviceA)
      try? IdentityStore.delete(service: serviceB)
    }
    let done = expectation(description: "secondary approves")
    var secondarySAS = ""
    DispatchQueue.global().async {
      do {
        let (_, sas) = try Pairing.authenticate(
          socket: b, identity: ib, role: "secondary",
          approve: {
            secondarySAS = $0
            return true
          }, service: serviceB)
        XCTAssertFalse(sas.isEmpty)
        done.fulfill()
      } catch { XCTFail("\(error)") }
    }
    let (_, sas) = try Pairing.authenticate(
      socket: a, identity: ia, role: "main", approve: { _ in true }, service: serviceA)
    wait(for: [done], timeout: 4)
    XCTAssertEqual(sas, secondarySAS)
    let savedA = try XCTUnwrap(IdentityStore.load(service: serviceA))
    let savedB = try XCTUnwrap(IdentityStore.load(service: serviceB))
    XCTAssertEqual(
      try JSONDecoder().decode([PairedPeer].self, from: savedA).first?.key, ib.publicKey)
    XCTAssertEqual(
      try JSONDecoder().decode([PairedPeer].self, from: savedB).first?.key, ia.publicKey)
    a.close()
    b.close()
  }

  func testThroughputMeasurementOverSocketpair() throws {
    var descriptors = [Int32](repeating: -1, count: 2)
    XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors), 0)
    let clientSocket = SocketTransport(fd: descriptors[0], interface: LinkInterface())
    let serverSocket = SocketTransport(fd: descriptors[1], interface: LinkInterface())
    let key = Data(repeating: 0x44, count: 32)
    let client = RecordConnection(
      socket: clientSocket, cipher: RecordCipher(sendKey: key, receiveKey: key))
    let server = RecordConnection(
      socket: serverSocket, cipher: RecordCipher(sendKey: key, receiveKey: key))
    let finished = expectation(description: "server handles measurement")
    DispatchQueue.global().async {
      do {
        try server.serveRequests()
        finished.fulfill()
      } catch {
        XCTFail("\(error)")
      }
    }
    try client.send(.video, Data(repeating: 1, count: 8192))
    try client.send(.control, ControlMessage.throughputEnd.encoded)
    let (channel, payload) = try client.receive()
    XCTAssertEqual(channel, .control)
    XCTAssertEqual(try ControlMessage.decode(payload), .throughputBytes(8192))
    try client.send(.control, ControlMessage.bye("done").encoded)
    wait(for: [finished], timeout: 2)
    clientSocket.close()
    serverSocket.close()
  }

  func testOneSidedForgetRequiresApprovalOnBothPeers() throws {
    var descriptors = [Int32](repeating: -1, count: 2)
    XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors), 0)
    let mainSocket = SocketTransport(fd: descriptors[0], interface: LinkInterface())
    let secondarySocket = SocketTransport(fd: descriptors[1], interface: LinkInterface())
    let mainIdentity = HandshakeIdentity()
    let secondaryIdentity = HandshakeIdentity()
    let mainService = "com.mtkg.macRemote.tests.main.\(UUID().uuidString)"
    let secondaryService = "com.mtkg.macRemote.tests.secondary.\(UUID().uuidString)"
    defer {
      try? IdentityStore.delete(service: mainService)
      try? IdentityStore.delete(service: secondaryService)
    }
    let stalePeer = PairedPeer(
      key: secondaryIdentity.publicKey, role: "secondary", name: "Secondary")
    let mainPeer = PairedPeer(
      key: mainIdentity.publicKey, role: "main", name: "Main")
    try IdentityStore.save(try JSONEncoder().encode([stalePeer]), service: mainService)
    try IdentityStore.save(try JSONEncoder().encode([mainPeer]), service: secondaryService)
    try Pairing.forget(service: secondaryService)

    let callbackLock = NSLock()
    var mainApprovalCount = 0
    var secondaryApprovalCount = 0
    let finished = expectation(description: "secondary re-pairs after forget")
    DispatchQueue.global().async {
      do {
        let (_, _) = try Pairing.authenticate(
          socket: secondarySocket,
          identity: secondaryIdentity,
          role: "secondary",
          approve: { _ in
            callbackLock.lock()
            secondaryApprovalCount += 1
            callbackLock.unlock()
            return true
          },
          service: secondaryService)
        finished.fulfill()
      } catch {
        XCTFail("\(error)")
      }
    }
    let (_, _) = try Pairing.authenticate(
      socket: mainSocket,
      identity: mainIdentity,
      role: "main",
      approve: { _ in
        callbackLock.lock()
        mainApprovalCount += 1
        callbackLock.unlock()
        return true
      },
      service: mainService)
    wait(for: [finished], timeout: 4)
    XCTAssertEqual(mainApprovalCount, 1)
    XCTAssertEqual(secondaryApprovalCount, 1)
    XCTAssertEqual(
      try JSONDecoder().decode(
        [PairedPeer].self, from: XCTUnwrap(IdentityStore.load(service: secondaryService))
      ).first?.key,
      mainIdentity.publicKey)
    mainSocket.close()
    secondarySocket.close()
  }

  func testRecordAcceptsMaximumPayloadRoundTrip() throws {
    let key = Data(repeating: 0x39, count: 32)
    let sender = RecordCipher(sendKey: key, receiveKey: key)
    let receiver = RecordCipher(sendKey: key, receiveKey: key)
    let payload = Data(repeating: 0xa5, count: 4 * 1024 * 1024 - 1)
    let record = try sender.seal(channel: .video, payload: payload)
    XCTAssertEqual(record.count, 4 * 1024 * 1024 + 20)
    let (channel, decoded) = try receiver.open(record)
    XCTAssertEqual(channel, .video)
    XCTAssertEqual(decoded, payload)
  }

  func testConcurrentRecordSendsPreserveWireAndCounterOrder() throws {
    var descriptors = [Int32](repeating: -1, count: 2)
    XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors), 0)
    let senderSocket = SocketTransport(fd: descriptors[0], interface: LinkInterface())
    let receiverSocket = SocketTransport(fd: descriptors[1], interface: LinkInterface())
    let key = Data(repeating: 0x62, count: 32)
    let sender = RecordConnection(
      socket: senderSocket, cipher: RecordCipher(sendKey: key, receiveKey: key))
    let receiver = RecordConnection(
      socket: receiverSocket, cipher: RecordCipher(sendKey: key, receiveKey: key))
    let group = DispatchGroup()
    let errors = NSLock()
    var sendFailed = false
    for sequence in 0..<64 {
      group.enter()
      DispatchQueue.global().async {
        defer { group.leave() }
        do {
          try sender.send(.control, Data(String(sequence).utf8))
        } catch {
          errors.lock()
          sendFailed = true
          errors.unlock()
        }
      }
    }
    var received = Set<String>()
    for _ in 0..<64 {
      let (channel, payload) = try receiver.receive()
      XCTAssertEqual(channel, .control)
      received.insert(String(decoding: payload, as: UTF8.self))
    }
    group.wait()
    XCTAssertFalse(sendFailed)
    XCTAssertEqual(received.count, 64)
    senderSocket.close()
    receiverSocket.close()
  }

  func testPairedPeersSkipApproval() throws {
    var descriptors = [Int32](repeating: -1, count: 2)
    XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors), 0)
    let mainSocket = SocketTransport(fd: descriptors[0], interface: LinkInterface())
    let secondarySocket = SocketTransport(fd: descriptors[1], interface: LinkInterface())
    let mainIdentity = HandshakeIdentity()
    let secondaryIdentity = HandshakeIdentity()
    let mainService = "com.mtkg.macRemote.tests.paired.main.\(UUID().uuidString)"
    let secondaryService = "com.mtkg.macRemote.tests.paired.secondary.\(UUID().uuidString)"
    defer {
      try? IdentityStore.delete(service: mainService)
      try? IdentityStore.delete(service: secondaryService)
    }
    try IdentityStore.save(
      try JSONEncoder().encode([
        PairedPeer(key: secondaryIdentity.publicKey, role: "secondary", name: "Secondary")
      ]),
      service: mainService)
    try IdentityStore.save(
      try JSONEncoder().encode([
        PairedPeer(key: mainIdentity.publicKey, role: "main", name: "Main")
      ]),
      service: secondaryService)
    let finished = expectation(description: "paired secondary connects")
    DispatchQueue.global().async {
      do {
        _ = try Pairing.authenticate(
          socket: secondarySocket,
          identity: secondaryIdentity,
          role: "secondary",
          approve: { _ in
            XCTFail("approval must be skipped")
            return false
          },
          service: secondaryService)
        finished.fulfill()
      } catch {
        XCTFail("\(error)")
      }
    }
    _ = try Pairing.authenticate(
      socket: mainSocket,
      identity: mainIdentity,
      role: "main",
      approve: { _ in
        XCTFail("approval must be skipped")
        return false
      },
      service: mainService)
    wait(for: [finished], timeout: 3)
    mainSocket.close()
    secondarySocket.close()
  }

  func testRejectedSASFailsBothSidesWithoutSavingKeys() throws {
    var descriptors = [Int32](repeating: -1, count: 2)
    XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors), 0)
    let mainSocket = SocketTransport(fd: descriptors[0], interface: LinkInterface())
    let secondarySocket = SocketTransport(fd: descriptors[1], interface: LinkInterface())
    let mainIdentity = HandshakeIdentity()
    let secondaryIdentity = HandshakeIdentity()
    let mainService = "com.mtkg.macRemote.tests.reject.main.\(UUID().uuidString)"
    let secondaryService = "com.mtkg.macRemote.tests.reject.secondary.\(UUID().uuidString)"
    defer {
      try? IdentityStore.delete(service: mainService)
      try? IdentityStore.delete(service: secondaryService)
    }
    let finished = expectation(description: "secondary rejects")
    DispatchQueue.global().async {
      do {
        _ = try Pairing.authenticate(
          socket: secondarySocket,
          identity: secondaryIdentity,
          role: "secondary",
          approve: { _ in false },
          service: secondaryService)
        XCTFail("rejected SAS must fail authentication")
      } catch {
        finished.fulfill()
      }
    }
    XCTAssertThrowsError(
      try Pairing.authenticate(
        socket: mainSocket,
        identity: mainIdentity,
        role: "main",
        approve: { _ in false },
        service: mainService))
    wait(for: [finished], timeout: 3)
    XCTAssertNil(try IdentityStore.load(service: mainService))
    XCTAssertNil(try IdentityStore.load(service: secondaryService))

    var asymmetricDescriptors = [Int32](repeating: -1, count: 2)
    XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &asymmetricDescriptors), 0)
    var noSigPipe: Int32 = 1
    for descriptor in asymmetricDescriptors {
      XCTAssertEqual(
        setsockopt(
          descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe,
          socklen_t(MemoryLayout<Int32>.size)), 0)
    }
    let approvingSocket = SocketTransport(
      fd: asymmetricDescriptors[0], interface: LinkInterface())
    let rejectingSocket = SocketTransport(
      fd: asymmetricDescriptors[1], interface: LinkInterface())
    let approvingService = "com.mtkg.macRemote.tests.reject.approving.\(UUID().uuidString)"
    let rejectingService = "com.mtkg.macRemote.tests.reject.rejecting.\(UUID().uuidString)"
    defer {
      try? IdentityStore.delete(service: approvingService)
      try? IdentityStore.delete(service: rejectingService)
      approvingSocket.close()
      rejectingSocket.close()
    }
    let asymmetricFinished = expectation(description: "rejecting side fails")
    DispatchQueue.global().async {
      do {
        _ = try Pairing.authenticate(
          socket: rejectingSocket,
          identity: HandshakeIdentity(),
          role: "secondary",
          approve: { _ in false },
          service: rejectingService)
        XCTFail("rejected SAS must fail authentication")
      } catch {
        asymmetricFinished.fulfill()
      }
    }
    XCTAssertThrowsError(
      try Pairing.authenticate(
        socket: approvingSocket,
        identity: HandshakeIdentity(),
        role: "main",
        approve: { _ in true },
        service: approvingService)
    ) { error in
      XCTAssertEqual(error as? RemoteError, .authenticationFailed)
    }
    wait(for: [asymmetricFinished], timeout: 3)
    XCTAssertNil(try IdentityStore.load(service: approvingService))
    XCTAssertNil(try IdentityStore.load(service: rejectingService))
  }

  func testPairingRejectsStaticKeySubstitutionOnSocketpair() throws {
    var descriptors = [Int32](repeating: -1, count: 2)
    XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors), 0)
    let mainSocket = SocketTransport(fd: descriptors[0], interface: LinkInterface())
    let forgedSocket = SocketTransport(fd: descriptors[1], interface: LinkInterface())
    let mainIdentity = HandshakeIdentity()
    let remoteIdentity = HandshakeIdentity()
    let substituteIdentity = HandshakeIdentity()
    let service = "com.mtkg.macRemote.tests.substitute.\(UUID().uuidString)"
    defer { try? IdentityStore.delete(service: service) }
    let forgedHelloSent = expectation(description: "forged confirm sent")
    DispatchQueue.global().async {
      do {
        let mainHello = try forgedSocket.receiveHello()
        let (remoteHello, ephemeral) = try remoteIdentity.makeHello()
        let forgedHello = try Hello(
          staticKey: substituteIdentity.publicKey,
          ephemeralKey: remoteHello.ephemeralKey,
          nonce: remoteHello.nonce)
        try forgedSocket.sendHello(forgedHello)
        let keys = try remoteIdentity.derive(
          local: forgedHello,
          localEphemeral: ephemeral,
          remote: mainHello,
          role: "secondary")
        let connection = RecordConnection(
          socket: forgedSocket,
          cipher: RecordCipher(sendKey: keys.s2m, receiveKey: keys.m2s))
        try connection.send(.control, ControlMessage.confirm.encoded)
        forgedHelloSent.fulfill()
      } catch {
        XCTFail("\(error)")
      }
    }
    XCTAssertThrowsError(
      try Pairing.authenticate(
        socket: mainSocket,
        identity: mainIdentity,
        role: "main",
        approve: { _ in true },
        service: service))
    wait(for: [forgedHelloSent], timeout: 3)
    XCTAssertNil(try IdentityStore.load(service: service))
    forgedSocket.close()
  }

  func testDiscoveryReceiveDeadlineWithContinuousLoopbackPackets() throws {
    let interface = LinkInterface(name: "lo0")
    guard interface.index != 0 else {
      throw XCTSkip("loopback interface is unavailable")
    }
    let sender = socket(AF_INET, SOCK_DGRAM, 0)
    XCTAssertGreaterThanOrEqual(sender, 0)
    var destination = sockaddr_in()
    destination.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    destination.sin_family = sa_family_t(AF_INET)
    destination.sin_port = Discovery.port.bigEndian
    destination.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let beacon = try Discovery.beaconData(
      role: "main", name: "Loopback", key: Data(repeating: 0x52, count: 32))
    let timerQueue = DispatchQueue(label: "MacRemoteCoreTests.discoveryDeadline.timer")
    let timer = DispatchSource.makeTimerSource(queue: timerQueue)
    timer.schedule(deadline: .now(), repeating: 0.1)
    timer.setEventHandler {
      beacon.withUnsafeBytes { bytes in
        withUnsafePointer(to: &destination) { pointer in
          pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
            _ = sendto(
              sender, bytes.baseAddress, bytes.count, 0, address,
              socklen_t(MemoryLayout<sockaddr_in>.size))
          }
        }
      }
    }
    timer.setCancelHandler { Darwin.close(sender) }
    timer.resume()
    defer {
      timer.cancel()
      timerQueue.sync {}
    }
    let start = ProcessInfo.processInfo.systemUptime
    let results = try Discovery.receive(interface: interface, timeout: 1.0)
    let elapsed = ProcessInfo.processInfo.systemUptime - start
    timer.cancel()
    timerQueue.sync {}
    XCTAssertTrue(results.isEmpty)
    XCTAssertLessThan(elapsed, 2.0)
  }

  func testDecodersAcceptDataSlicesWithNonzeroStartIndex() throws {
    let originalHello = try hello()
    var helloContainer = Data([0xff])
    helloContainer.append(originalHello.encoded())
    let helloSlice = helloContainer[1...]
    XCTAssertNotEqual(helloSlice.startIndex, 0)
    XCTAssertEqual(try Hello.decode(helloSlice), originalHello)

    let originalControl = ControlMessage.ping(123).encoded
    var controlContainer = Data([0xff])
    controlContainer.append(originalControl)
    let controlSlice = controlContainer[1...]
    XCTAssertEqual(try ControlMessage.decode(controlSlice), .ping(123))

    let key = Data(repeating: 0x28, count: 32)
    let record = try RecordCipher(sendKey: key, receiveKey: key)
      .seal(channel: .control, payload: originalControl)
    var recordContainer = Data([0xff])
    recordContainer.append(record)
    let recordSlice = recordContainer[1...]
    XCTAssertEqual(try RecordCipher(sendKey: key, receiveKey: key).open(recordSlice).0, .control)

    let beacon = try Discovery.beaconData(
      role: "main", name: "Slice", key: Data(repeating: 0x19, count: 32))
    var beaconContainer = Data([0xff])
    beaconContainer.append(beacon)
    let beaconSlice = beaconContainer[1...]
    XCTAssertNoThrow(
      try Discovery.decodeBeacon(
        beaconSlice, ownKey: nil, sourceIsLocal: false))
  }

  func testRecordRoundTripTamperOrderReplayAndLimit() throws {
    let key = Data(repeating: 8, count: 32)
    let tx = RecordCipher(sendKey: key, receiveKey: key)
    let rx = RecordCipher(sendKey: key, receiveKey: key)
    let one = try tx.seal(channel: .control, payload: Data("one".utf8))
    let two = try tx.seal(channel: .video, payload: Data("two".utf8))
    XCTAssertEqual(try rx.open(one).1, Data("one".utf8))
    XCTAssertThrowsError(try rx.open(one))
    XCTAssertThrowsError(try RecordCipher(sendKey: key, receiveKey: key).open(two))
    let altered = one.dropLast() + Data([one.last! ^ 1])
    XCTAssertThrowsError(try RecordCipher(sendKey: key, receiveKey: key).open(altered))
    XCTAssertThrowsError(
      try tx.seal(channel: .video, payload: Data(repeating: 0, count: 4 * 1024 * 1024)))
  }

  func testBeaconValidationIncludingServiceKeyNameAndSize() throws {
    let b = Beacon(role: "main", name: "Mac", key: Data(repeating: 0, count: 32))
    XCTAssertNoThrow(try b.validate())
    XCTAssertThrowsError(
      try Beacon(role: "main", name: "\n", key: Data(repeating: 0, count: 32)).validate())
    XCTAssertThrowsError(
      try Beacon(
        role: "main", name: String(repeating: "x", count: 65), key: Data(repeating: 0, count: 32)
      ).validate())
    XCTAssertThrowsError(try Beacon(role: "main", name: "Mac", key: Data([1])).validate())
    XCTAssertThrowsError(
      try Beacon(role: "other", name: "Mac", key: Data(repeating: 0, count: 32)).validate())
    XCTAssertThrowsError(
      try Beacon(role: "main", name: "", key: Data(repeating: 0, count: 32)).validate())
    XCTAssertThrowsError(try b.validate(ownKey: Data(repeating: 0, count: 32)))
    XCTAssertThrowsError(try b.validate(sourceIsLocal: true))
    let badJSON =
      "{\"svc\":\"other\",\"proto\":1," + "\"role\":\"main\",\"name\":\"Mac\","
      + "\"key\":\"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=\","
      + "\"ready\":true}"
    let bad = Data(badJSON.utf8)
    XCTAssertThrowsError(try Discovery.decodeBeacon(bad, ownKey: nil, sourceIsLocal: false))
    XCTAssertThrowsError(
      try Discovery.decodeBeacon(Data(repeating: 0, count: 1025), ownKey: nil, sourceIsLocal: false)
    )
  }

  func testControlMessagesAndLatencyStatistics() throws {
    for m: ControlMessage in [
      .confirm, .approve, .reject, .peerState(true), .peerState(false), .ping(42), .pong(42),
      .bye("done"), .throughputEnd, .throughputBytes(1024),
    ] {
      XCTAssertEqual(try ControlMessage.decode(m.encoded), m)
    }
    XCTAssertThrowsError(try ControlMessage.decode(Data([99])))
    let s = latencySummary([5, 1, 2, 3, 100])
    XCTAssertEqual(s.median, 3)
    XCTAssertEqual(s.p95, 100)
  }

  func testKeychainRoundTripDeleteWithIsolatedService() throws {
    let service = "com.mtkg.macRemote.tests.\(UUID().uuidString)"
    defer { try? IdentityStore.delete(service: service) }
    let value = Data("secret".utf8)
    try IdentityStore.save(value, service: service)
    XCTAssertEqual(try IdentityStore.load(service: service), value)
    try IdentityStore.delete(service: service)
    XCTAssertNil(try IdentityStore.load(service: service))
  }
}
