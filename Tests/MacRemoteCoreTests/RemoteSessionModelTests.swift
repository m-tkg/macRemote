import AppKit
import Combine
import CoreGraphics
import Darwin
import Foundation
import IOSurface
import VideoToolbox
import MacRemoteVirtualDisplay
import XCTest

@testable import MacRemote
@testable import MacRemoteCore

private final class RecordingCGEventPoster: CGEventPosting {
  private(set) var events: [CGEvent] = []
  func post(_ event: CGEvent) { events.append(event) }
}

private final class StubTCPListener: SessionTCPListener {
  private let onClose: () -> Void
  init(onClose: @escaping () -> Void = {}) { self.onClose = onClose }
  func accept(timeout: TimeInterval) throws -> SocketTransport? {
    Thread.sleep(forTimeInterval: min(timeout, 0.02))
    return nil
  }

  func close() { onClose() }
}

private final class FailingTCPListener: SessionTCPListener {
  private let onAccept: () -> Void
  init(onAccept: @escaping () -> Void) { self.onAccept = onAccept }
  func accept(timeout: TimeInterval) throws -> SocketTransport? {
    onAccept()
    throw NSError(domain: NSPOSIXErrorDomain, code: Int(EMFILE))
  }
  func close() {}
}

private final class StubBeaconListener: SessionBeaconListener {
  private let condition = NSCondition()
  private let onUpdate: ([LinkInterface]) -> Void
  private var pending: [(Beacon, String, String)] = []
  private var isClosed = false
  private var interfaceUpdates: [[LinkInterface]] = []

  init(onUpdate: @escaping ([LinkInterface]) -> Void = { _ in }) {
    self.onUpdate = onUpdate
  }

  func offer(_ beacon: Beacon, address: String, interfaceName: String) {
    condition.lock()
    pending.append((beacon, address, interfaceName))
    condition.signal()
    condition.unlock()
  }
  func updateInterfaces(_ interfaces: [LinkInterface]) {
    condition.lock()
    interfaceUpdates.append(interfaces)
    condition.signal()
    condition.unlock()
    onUpdate(interfaces)
  }
  func close() {
    condition.lock()
    isClosed = true
    condition.broadcast()
    condition.unlock()
  }
  func receiveNextWithInterface(timeout: TimeInterval) throws -> (Beacon, String, String)? {
    condition.lock()
    defer { condition.unlock() }
    let deadline = Date(timeIntervalSinceNow: timeout)
    while pending.isEmpty, !isClosed, condition.wait(until: deadline) {}
    return pending.isEmpty ? nil : pending.removeFirst()
  }
}

final class RemoteSessionModelTests: MemoryStoreTestCase {
  func testReceiveMainHEVCGapSendsARequestKeyframeControlRecord() throws {
    var descriptors = [Int32](repeating: -1, count: 2)
    XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors), 0)
    let key = Data(repeating: 0x4d, count: 32)
    let mainSocket = SocketTransport(fd: descriptors[0], interface: LinkInterface())
    let secondarySocket = SocketTransport(fd: descriptors[1], interface: LinkInterface())
    defer { mainSocket.close(); secondarySocket.close() }
    let main = RecordConnection(socket: mainSocket,
      cipher: RecordCipher(sendKey: key, receiveKey: key))
    let secondary = RecordConnection(socket: secondarySocket,
      cipher: RecordCipher(sendKey: key, receiveKey: key))
    let model = RemoteSessionModel(allowsTestSessions: true)

    var recovery = HEVCRecoveryState()
    XCTAssertEqual(recovery.begin(frame: 40, isKeyframe: true), .decode)
    recovery.didDecode(frame: 40)
    let action = model.beginMainHEVCFrame(recovery: &recovery, frame: 42, isKeyframe: false) {
      try? main.send(.control, ControlMessage.requestKeyframe.encoded)
    }
    XCTAssertEqual(action, .discardAndRequestKeyframe)
    let (channel, payload) = try secondary.receive()
    XCTAssertEqual(channel, .control)
    XCTAssertEqual(try ControlMessage.decode(payload), .requestKeyframe)
  }

  func testVideoToolboxHEVCRoundTripKeepsDimensionsAndPSNR() throws {
    guard VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) else {
      throw XCTSkip("This Mac does not report hardware HEVC decode support")
    }
    let width = 640
    let height = 360
    let attributes: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
    var source: CVPixelBuffer?
    XCTAssertEqual(CVPixelBufferCreate(
      kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
      attributes as CFDictionary, &source), kCVReturnSuccess)
    let input = try XCTUnwrap(source)
    XCTAssertEqual(CVPixelBufferLockBaseAddress(input, []), kCVReturnSuccess)
    let inputBytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(input))
      .assumingMemoryBound(to: UInt8.self)
    let inputStride = CVPixelBufferGetBytesPerRow(input)
    for y in 0..<height {
      for x in 0..<width {
        let offset = y * inputStride + x * 4
        let level = UInt8(((x / 3 + y / 3) * 4) & 0xff)
        inputBytes[offset] = level
        inputBytes[offset + 1] = level
        inputBytes[offset + 2] = level
        inputBytes[offset + 3] = 255
      }
    }
    CVPixelBufferUnlockBaseAddress(input, [])
    CVBufferSetAttachment(input, kCVImageBufferColorPrimariesKey,
      kCVImageBufferColorPrimaries_P3_D65, .shouldPropagate)
    CVBufferSetAttachment(input, kCVImageBufferTransferFunctionKey,
      kCVImageBufferTransferFunction_sRGB, .shouldPropagate)

    let encoder = try HEVCEncoder(width: width, height: height)
    var encodedFrames: [(Data, Bool)] = []
    for frame in 0..<3 {
      encodedFrames.append(try encoder.encode(input,
        captureTimeNanoseconds: UInt64(frame + 1) * 16_666_667, forceKeyframe: frame != 1))
    }
    XCTAssertEqual(encodedFrames.map { $0.1 }, [true, false, true], "forced keyframe must be delivered")
    let decoder = HEVCDecoder(width: width, height: height)
    let decodedFrames = try encodedFrames.map { try decoder.decode($0.0, isKeyframe: $0.1) }
    var videoRangeBuffer: CVPixelBuffer?
    XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, width, height,
      kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attributes as CFDictionary,
      &videoRangeBuffer), kCVReturnSuccess)
    let videoRangeInput = try XCTUnwrap(videoRangeBuffer)
    XCTAssertEqual(CVPixelBufferLockBaseAddress(videoRangeInput, []), kCVReturnSuccess)
    let yPlane = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(videoRangeInput, 0))
      .assumingMemoryBound(to: UInt8.self)
    let yStride = CVPixelBufferGetBytesPerRowOfPlane(videoRangeInput, 0)
    for y in 0..<height { memset(yPlane.advanced(by: y * yStride), 120, width) }
    let uvPlane = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(videoRangeInput, 1))
      .assumingMemoryBound(to: UInt8.self)
    let uvStride = CVPixelBufferGetBytesPerRowOfPlane(videoRangeInput, 1)
    for y in 0..<(height / 2) { memset(uvPlane.advanced(by: y * uvStride), 128, width) }
    CVPixelBufferUnlockBaseAddress(videoRangeInput, [])
    CVBufferSetAttachment(videoRangeInput, kCVImageBufferColorPrimariesKey,
      kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
    CVBufferSetAttachment(videoRangeInput, kCVImageBufferTransferFunctionKey,
      kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
    let encodedVideoRange = try encoder.encode(videoRangeInput,
      captureTimeNanoseconds: 66_666_668, forceKeyframe: true)
    let decodedVideoRange = try decoder.decode(encodedVideoRange.0, isKeyframe: encodedVideoRange.1)
    XCTAssertEqual(CVPixelBufferGetPixelFormatType(decodedVideoRange.pixelBuffer),
      kCVPixelFormatType_32BGRA)
    let surface = try XCTUnwrap(decodedFrames.last?.surface)
    XCTAssertEqual(IOSurfaceGetWidth(surface), width)
    XCTAssertEqual(IOSurfaceGetHeight(surface), height)
    XCTAssertEqual(IOSurfaceLock(surface, .readOnly, nil), kIOReturnSuccess)
    XCTAssertEqual(CVPixelBufferLockBaseAddress(input, .readOnly), kCVReturnSuccess)
    defer { CVPixelBufferUnlockBaseAddress(input, .readOnly) }
    defer { IOSurfaceUnlock(surface, .readOnly, nil) }
    let outputBytes = IOSurfaceGetBaseAddress(surface).assumingMemoryBound(to: UInt8.self)
    let outputStride = IOSurfaceGetBytesPerRow(surface)
    var squaredError = 0.0
    var samples = 0
    for y in 0..<height {
      for x in 0..<width {
        let a = y * inputStride + x * 4
        let b = y * outputStride + x * 4
        for channel in 0..<3 {
          let difference = Double(inputBytes[a + channel]) - Double(outputBytes[b + channel])
          squaredError += difference * difference
          samples += 1
        }
      }
    }
    let mse = squaredError / Double(samples)
    let psnr = mse == 0 ? 100 : 10 * log10(255 * 255 / mse)
    XCTAssertGreaterThan(psnr, 30, "PSNR \(psnr) dB")
    encoder.invalidate()
    decoder.invalidate()
  }

  func testSecondaryOnlySelectsConnectedInterfaceAfterExploration() {
    XCTAssertNil(RemoteSessionModel.interfaceSelectionAfterSecondaryConnection(
      wasExploring: false, interfaceName: "en8"))
    XCTAssertEqual(RemoteSessionModel.interfaceSelectionAfterSecondaryConnection(
      wasExploring: true, interfaceName: "en8"), "en8")
    XCTAssertTrue(RemoteSessionModel.canStartExploration(connected: false, connecting: false))
    XCTAssertFalse(RemoteSessionModel.canStartExploration(connected: true, connecting: false))
    XCTAssertFalse(RemoteSessionModel.canStartExploration(connected: false, connecting: true))
  }

  func testSecondaryConnectionUpdatesSelectionOnlyWhenExploring() {
    let model = RemoteSessionModel(
      screenPermissionCheck: { false }, inputPostingPermissionCheck: { false },
      interfaceResolver: { _ in [] }, interfaceCandidateResolver: { [] },
      allowsTestSessions: true)
    model.start(settings: SessionSettings(
      role: .secondary, interfaceName: "auto", compression: .none,
      maximumInFlight: 1, clipboardSharingEnabled: false))
    model.adoptSecondaryConnectionInterface("en8")
    XCTAssertEqual(model.settings.interfaceName, "auto")
    model.startExploration()
    model.adoptSecondaryConnectionInterface("en8")
    XCTAssertEqual(model.settings.interfaceName, "en8")
    XCTAssertFalse(model.isExploring)
    model.stop()
  }

  func testExplorationTimeoutPublishesRetryMessage() {
    let lock = NSLock()
    var now: UInt64 = 0
    let message = expectation(description: "timeout retry instructions")
    let model = RemoteSessionModel(
      interfaceCandidateResolver: { [] },
      explorationClock: {
        lock.lock(); defer { lock.unlock() }
        return now
      }, allowsTestSessions: true)
    let subscription = model.$explorationMessage
      .compactMap { $0 }
      .sink { value in
        if value == L10n.string("相手が見つかりませんでした。両方の Mac で『探索』を押してください") {
          message.fulfill()
        }
      }
    model.startExploration()
    lock.lock(); now = 60_000_000_000; lock.unlock()
    wait(for: [message], timeout: 3)
    XCTAssertFalse(model.isExploring)
    withExtendedLifetime(subscription) {}
  }

  func testAutomaticConnectionRequiresCurrentCandidateAndLinkLocalEndpoint() {
    let candidate = LinkInterface(name: "en7", preferredIPv4Address: "169.254.4.8")
    func peer(address: String, interfaceName: String = "en7") -> DiscoveredPeer {
      DiscoveredPeer(name: "Primary", address: address, interfaceName: interfaceName,
                     key: Data(repeating: 1, count: 32), ready: true, proto: protocolVersion)
    }
    XCTAssertTrue(RemoteSessionModel.peerIsAllowedForConnection(
      peer(address: "169.254.4.9"), configuredInterfaceName: "auto", candidates: [candidate]))
    XCTAssertFalse(RemoteSessionModel.peerIsAllowedForConnection(
      peer(address: "169.254.4.9", interfaceName: "en8"), configuredInterfaceName: "auto",
      candidates: [candidate]))
    XCTAssertFalse(RemoteSessionModel.peerIsAllowedForConnection(
      peer(address: "192.0.2.9"), configuredInterfaceName: "auto", candidates: [candidate]))
  }

  func testUnexpectedDisconnectReturnsToPeerListAndManualConnectionCanStart() throws {
    let identityService = "com.mtkg.macRemote.test.disconnect.identity.\(UUID().uuidString)"
    let peerService = "com.mtkg.macRemote.test.disconnect.peer.\(UUID().uuidString)"
    let beaconPort = try unusedPort(type: SOCK_DGRAM)
    let tcpPort = try unusedPort(type: SOCK_STREAM)
    let model = RemoteSessionModel(
      identityService: identityService, peerService: peerService,
      beaconPort: beaconPort, tcpPort: tcpPort,
      screenPermissionCheck: { false }, interfaceResolver: { _ in [LinkInterface(name: "lo0")] },
      identityStore: IdentityStoreProvider.current, allowsTestSessions: true)
    defer {
      model.stop()
      try? IdentityStoreProvider.current.delete(service: identityService)
      try? IdentityStoreProvider.current.delete(service: peerService)
    }

    let ready = expectation(description: "Main discovery started")
    let statusSubscription = model.$status.sink { status in
      if status.contains("lo0") { ready.fulfill() }
    }
    model.start(settings: SessionSettings(
      role: .main, interfaceName: "lo0", compression: .none,
      maximumInFlight: 1, clipboardSharingEnabled: false))
    wait(for: [ready], timeout: 5)

    model.connect(to: DiscoveredPeer(
      name: "Secondary", address: "127.0.0.1", interfaceName: "lo0",
      key: Data(repeating: 4, count: 32), ready: true, proto: protocolVersion))
    XCTAssertTrue(model.connecting)
    model.disconnect()
    XCTAssertFalse(model.connected)
    XCTAssertFalse(model.connecting)
    XCTAssertFalse(model.displayTransitioning)
    XCTAssertEqual(model.status, L10n.string("切断されました"))

    let connecting = expectation(description: "manual connection starts")
    let connectionSubscription = model.$connecting
      .dropFirst()
      .filter { $0 }
      .sink { _ in connecting.fulfill() }
    model.connect(to: DiscoveredPeer(
      name: "Secondary", address: "127.0.0.1", interfaceName: "lo0",
      key: Data(repeating: 3, count: 32), ready: true, proto: protocolVersion))
    wait(for: [connecting], timeout: 5)
    withExtendedLifetime(statusSubscription) {}
    withExtendedLifetime(connectionSubscription) {}
  }

  func testSecondaryExplorationUsesEveryInterfaceThenReturnsToConfiguredInterface() throws {
    let candidates = [
      NetworkInterfaceCandidate(
        name: "en0", ipv4Addresses: ["198.51.100.45"], isUp: true, isWired: true,
        isWireless: true, kind: .wifi),
      NetworkInterfaceCandidate(
        name: "en8", ipv4Addresses: ["169.254.1.8"], isUp: true, isWired: true,
        kind: .usb),
    ]
    let model = RemoteSessionModel(
      interfaceResolver: { [LinkInterface(name: $0)] },
      interfaceCandidateResolver: { candidates }, allowsTestSessions: true)
    defer { model.stop() }

    model.startExploration()
    XCTAssertEqual(
      try model.interfacesForCurrentMode(configuredName: "auto").map(\.name), ["en0", "en8"])
    model.cancelExploration()
    XCTAssertFalse(model.isExploring)
    XCTAssertEqual(
      try model.interfacesForCurrentMode(configuredName: "en8").map(\.name), ["en8"])
  }

  func testSecondaryListenerSetExpandsForExplorationAndRestoresAfterCancel() throws {
    let identityService = "com.mtkg.macRemote.test.explore.identity.\(UUID().uuidString)"
    let peerService = "com.mtkg.macRemote.test.explore.peer.\(UUID().uuidString)"
    let beaconPort = try unusedPort(type: SOCK_DGRAM)
    let tcpPort = try unusedPort(type: SOCK_STREAM)
    let candidates = [
      NetworkInterfaceCandidate(
        name: "en0", ipv4Addresses: ["198.51.100.45"], isUp: true, isWired: true,
        isWireless: true, kind: .wifi),
      NetworkInterfaceCandidate(
        name: "en8", ipv4Addresses: ["169.254.1.8"], isUp: true, isWired: true,
        kind: .usb),
    ]
    let lock = NSLock()
    var createdNames = Set<String>()
    var allListenerNamesCreated = false
    var explorationEnded = false
    var explorationListenerClosed = false
    let allListeners = expectation(description: "exploration listeners created for all interfaces")
    let explorationListenerRemoved = expectation(description: "exploration-only listener closed")
    let model = RemoteSessionModel(
      identityService: identityService, peerService: peerService,
      beaconPort: beaconPort, tcpPort: tcpPort,
      screenPermissionCheck: { false }, inputPostingPermissionCheck: { false },
      inputPostingPermissionRequest: { false },
      interfaceResolver: { [LinkInterface(name: $0)] },
      interfaceCandidateResolver: { candidates },
      tcpListenerFactory: { interface, _ in
        lock.lock()
        createdNames.insert(interface.name)
        if createdNames.isSuperset(of: ["en0", "en8"]), !allListenerNamesCreated {
          allListenerNamesCreated = true
          allListeners.fulfill()
        }
        lock.unlock()
        return StubTCPListener(onClose: {
          guard interface.name == "en0" else { return }
          lock.lock()
          let shouldFulfill = explorationEnded && !explorationListenerClosed
          explorationListenerClosed = true
          lock.unlock()
          if shouldFulfill { explorationListenerRemoved.fulfill() }
        })
      },
      identityStore: IdentityStoreProvider.current, allowsTestSessions: true)
    defer {
      model.stop()
      try? IdentityStoreProvider.current.delete(service: identityService)
      try? IdentityStoreProvider.current.delete(service: peerService)
    }

    model.start(settings: SessionSettings(
      role: .secondary, interfaceName: "en8", compression: .none,
      maximumInFlight: 1, clipboardSharingEnabled: false))
    model.startExploration()
    wait(for: [allListeners], timeout: 5)
    lock.lock(); explorationEnded = true; lock.unlock()
    model.cancelExploration()
    wait(for: [explorationListenerRemoved], timeout: 5)
    XCTAssertEqual(model.settings.interfaceName, "en8")
  }

  func testInterfaceSignatureRebindsCandidatesBeaconAndTCPListenersAfterExploration() throws {
    let identityService = "com.mtkg.macRemote.test.signature.identity.\(UUID().uuidString)"
    let peerService = "com.mtkg.macRemote.test.signature.peer.\(UUID().uuidString)"
    let candidate = NetworkInterfaceCandidate(
      name: "en8", ipv4Addresses: ["169.254.1.8", "192.0.2.8"], isUp: true,
      isWired: true, kind: .usb)
    let lock = NSLock()
    var beaconPreferences: [String?] = []
    var tcpPreferences: [String?] = []
    let initialBeacon = expectation(description: "normal auto beacon binding")
    let explorationBeacon = expectation(description: "unrestricted exploration beacon binding")
    let restoredBeacon = expectation(description: "link-local auto beacon binding restored")
    let initialTCP = expectation(description: "normal auto TCP listener")
    let explorationTCP = expectation(description: "exploration TCP listener")
    let restoredTCP = expectation(description: "normal auto TCP listener recreated")
    let beaconListener = StubBeaconListener(onUpdate: { interfaces in
      guard interfaces.count == 1 else { return }
      let address = interfaces[0].preferredIPv4Address
      lock.lock()
      beaconPreferences.append(address)
      let count = beaconPreferences.filter { $0 == address }.count
      lock.unlock()
      if address == "169.254.1.8", count == 1 { initialBeacon.fulfill() }
      if address == nil { explorationBeacon.fulfill() }
      if address == "169.254.1.8", count == 2 { restoredBeacon.fulfill() }
    })
    let model = RemoteSessionModel(
      identityService: identityService, peerService: peerService,
      screenPermissionCheck: { false }, inputPostingPermissionCheck: { false },
      interfaceResolver: { _ in [LinkInterface(name: "en8", kind: .usb)] },
      interfaceCandidateResolver: { [candidate] },
      tcpListenerFactory: { interface, _ in
        let address = interface.preferredIPv4Address
        lock.lock()
        tcpPreferences.append(address)
        let count = tcpPreferences.filter { $0 == address }.count
        lock.unlock()
        if address == "169.254.1.8", count == 1 { initialTCP.fulfill() }
        if address == nil { explorationTCP.fulfill() }
        if address == "169.254.1.8", count == 2 { restoredTCP.fulfill() }
        return StubTCPListener()
      }, beaconListenerFactory: { _, _, _ in beaconListener },
      beaconBroadcaster: { _, _, _, _ in },
      identityStore: IdentityStoreProvider.current, allowsTestSessions: true)
    defer {
      model.stop()
      try? IdentityStoreProvider.current.delete(service: identityService)
      try? IdentityStoreProvider.current.delete(service: peerService)
    }
    model.start(settings: SessionSettings(
      role: .secondary, interfaceName: "auto", compression: .none,
      maximumInFlight: 1, clipboardSharingEnabled: false))
    wait(for: [initialBeacon, initialTCP], timeout: 5)
    XCTAssertEqual(model.activeInterfaceCandidatesSnapshot().first?.preferredIPv4Address,
                   "169.254.1.8")

    model.startExploration()
    wait(for: [explorationBeacon, explorationTCP], timeout: 5)
    model.cancelExploration()
    wait(for: [restoredBeacon, restoredTCP], timeout: 5)
    let deadline = Date(timeIntervalSinceNow: 2)
    while model.activeInterfaceCandidatesSnapshot().first?.preferredIPv4Address != "169.254.1.8",
      Date() < deadline
    {
      Thread.sleep(forTimeInterval: 0.01)
    }
    XCTAssertEqual(model.activeInterfaceCandidatesSnapshot().first?.preferredIPv4Address,
                   "169.254.1.8")
  }

  func testMultiInterfaceExplorationSelectsPreferredPeerAndRemovesOtherInterface() throws {
    let identityService = "com.mtkg.macRemote.test.multi-peer.identity.\(UUID().uuidString)"
    let peerService = "com.mtkg.macRemote.test.multi-peer.peer.\(UUID().uuidString)"
    let candidates = [
      NetworkInterfaceCandidate(
        name: "bridge0", ipv4Addresses: ["169.254.1.1"], isUp: true,
        isWired: true, kind: .thunderboltBridge),
      NetworkInterfaceCandidate(
        name: "en0", ipv4Addresses: ["198.51.100.45"], isUp: true,
        isWired: true, isWireless: true, kind: .wifi),
    ]
    let listener = StubBeaconListener()
    let model = RemoteSessionModel(
      identityService: identityService, peerService: peerService,
      interfaceResolver: { _ in [LinkInterface(name: "bridge0", kind: .thunderboltBridge)] },
      interfaceCandidateResolver: { candidates },
      beaconListenerFactory: { _, _, _ in listener },
      beaconBroadcaster: { _, _, _, _ in },
      identityStore: IdentityStoreProvider.current, allowsTestSessions: true)
    defer {
      model.stop()
      try? IdentityStoreProvider.current.delete(service: identityService)
      try? IdentityStoreProvider.current.delete(service: peerService)
    }
    model.start(settings: SessionSettings(
      role: .main, interfaceName: "auto", compression: .none,
      maximumInFlight: 1, clipboardSharingEnabled: false))
    model.startExploration()
    let bothPeersVisible = expectation(description: "same peer observed on both interfaces")
    var didSeeBothPeers = false
    let peersToken = model.$peers.sink { peers in
      let names = Set(peers.filter { $0.key == Data(repeating: 5, count: 32) }
        .map(\.interfaceName))
      if names.isSuperset(of: ["bridge0", "en0"]), !didSeeBothPeers {
        didSeeBothPeers = true
        bothPeersVisible.fulfill()
      }
    }
    let beacon = Beacon(
      role: "secondary", name: "Secondary", key: Data(repeating: 5, count: 32), ready: true)
    listener.offer(beacon, address: "169.254.1.2", interfaceName: "bridge0")
    listener.offer(beacon, address: "198.51.100.46", interfaceName: "en0")
    wait(for: [bothPeersVisible], timeout: 5)

    let selected = expectation(description: "preferred interface chosen after settle")
    var didSelectPreferredInterface = false
    let selectionToken = model.$settings.sink { settings in
      if settings.interfaceName == "bridge0" && !model.isExploring
        && !didSelectPreferredInterface
      {
        didSelectPreferredInterface = true
        selected.fulfill()
      }
    }
    wait(for: [selected], timeout: 5)
    let onlyPreferredPeer = expectation(description: "nonselected interface peer removed")
    var didRemoveOtherPeer = false
    let finalPeersToken = model.$peers.sink { peers in
      if peers.contains(where: { $0.key == Data(repeating: 5, count: 32) })
        && peers.filter({ $0.key == Data(repeating: 5, count: 32) })
          .allSatisfy({ $0.interfaceName == "bridge0" })
        && !didRemoveOtherPeer
      {
        didRemoveOtherPeer = true
        onlyPreferredPeer.fulfill()
      }
    }
    wait(for: [onlyPreferredPeer], timeout: 5)
    XCTAssertEqual(model.peers.filter { $0.key == Data(repeating: 5, count: 32) }
      .map(\.interfaceName), ["bridge0"])
    withExtendedLifetime(peersToken) {}
    withExtendedLifetime(selectionToken) {}
    withExtendedLifetime(finalPeersToken) {}
  }

  func testBeaconBroadcastContinuesAcrossExplorationStartAndFinish() throws {
    let candidate = NetworkInterfaceCandidate(
      name: "en8", ipv4Addresses: ["169.254.1.8"], isUp: true, isWired: true, kind: .usb)
    let lock = NSLock()
    var phase = 0
    var initialSent = false
    var explorationSent = false
    var normalSent = false
    let initialBroadcast = expectation(description: "initial beacon broadcast")
    let exploringBroadcast = expectation(description: "beacon broadcast during exploration")
    let normalBroadcast = expectation(description: "beacon broadcast after exploration")
    let model = RemoteSessionModel(
      identityService: "com.mtkg.macRemote.test.beacon.identity.\(UUID().uuidString)",
      peerService: "com.mtkg.macRemote.test.beacon.peer.\(UUID().uuidString)",
      screenPermissionCheck: { false }, inputPostingPermissionCheck: { false },
      interfaceResolver: { _ in [LinkInterface(name: "en8", kind: .usb)] },
      interfaceCandidateResolver: { [candidate] },
      tcpListenerFactory: { _, _ in StubTCPListener() },
      beaconBroadcaster: { _, _, _, _ in
        lock.lock()
        let currentPhase = phase
        let shouldFulfill: Bool
        switch currentPhase {
        case 0 where !initialSent: initialSent = true; shouldFulfill = true
        case 1 where !explorationSent: explorationSent = true; shouldFulfill = true
        case 2 where !normalSent: normalSent = true; shouldFulfill = true
        default: shouldFulfill = false
        }
        lock.unlock()
        guard shouldFulfill else { return }
        if currentPhase == 0 { initialBroadcast.fulfill() }
        if currentPhase == 1 { exploringBroadcast.fulfill() }
        if currentPhase == 2 { normalBroadcast.fulfill() }
      },
      identityStore: IdentityStoreProvider.current, allowsTestSessions: true)
    defer { model.stop() }
    model.start(settings: SessionSettings(
      role: .secondary, interfaceName: "auto", compression: .none,
      maximumInFlight: 1, clipboardSharingEnabled: false))
    wait(for: [initialBroadcast], timeout: 5)
    lock.lock(); phase = 1; lock.unlock()
    model.startExploration()
    wait(for: [exploringBroadcast], timeout: 4)
    lock.lock(); phase = 2; lock.unlock()
    model.cancelExploration()
    wait(for: [normalBroadcast], timeout: 4)
  }

  func testInterfaceCandidatesResolveOffMainAndPublishPickerOptions() {
    let resolverRanOffMain = expectation(description: "inventory resolver on serial worker queue")
    let candidate = NetworkInterfaceCandidate(
      name: "en8", ipv4Addresses: ["169.254.1.8"], isUp: true, isWired: true, kind: .usb)
    let model = RemoteSessionModel(interfaceCandidateResolver: {
      if !Thread.isMainThread { resolverRanOffMain.fulfill() }
      return [candidate]
    }, allowsTestSessions: true)
    let optionsPublished = expectation(description: "picker options updated on main")
    let subscription = model.$interfaceOptions
      .dropFirst()
      .filter { $0.contains(where: { $0.name == "en99" }) }
      .sink { _ in
        XCTAssertTrue(Thread.isMainThread)
        optionsPublished.fulfill()
      }
    model.refreshInterfaceOptions(savedName: "en99")
    wait(for: [resolverRanOffMain, optionsPublished], timeout: 3)
    XCTAssertEqual(model.interfaceOptions.map(\.name), ["en8", "en99"])
    withExtendedLifetime(subscription) {}
  }

  func testInterfaceCandidateCacheRefreshesAfterOneSecond() throws {
    let lock = NSLock()
    var resolverCalls = 0
    let candidate = NetworkInterfaceCandidate(
      name: "en8", ipv4Addresses: ["169.254.1.8"], isUp: true, isWired: true, kind: .usb)
    let model = RemoteSessionModel(
      interfaceResolver: { [LinkInterface(name: $0, kind: .usb)] },
      interfaceCandidateResolver: {
        lock.lock(); resolverCalls += 1; lock.unlock()
        return [candidate]
      }, allowsTestSessions: true)
    _ = try model.interfacesForCurrentMode(configuredName: "en8")
    _ = try model.interfacesForCurrentMode(configuredName: "en8")
    lock.lock(); let immediateCalls = resolverCalls; lock.unlock()
    XCTAssertEqual(immediateCalls, 1)
    Thread.sleep(forTimeInterval: 1.05)
    _ = try model.interfacesForCurrentMode(configuredName: "en8")
    lock.lock(); let refreshedCalls = resolverCalls; lock.unlock()
    XCTAssertEqual(refreshedCalls, 2)
  }

  func testMismatchedVersionPeerIsListedButNotCountedDuringExploration() throws {
    let identityService = "com.mtkg.macRemote.test.version.identity.\(UUID().uuidString)"
    let peerService = "com.mtkg.macRemote.test.version.peer.\(UUID().uuidString)"
    let candidate = NetworkInterfaceCandidate(
      name: "en0", ipv4Addresses: ["198.51.100.45"], isUp: true,
      isWired: true, isWireless: true, kind: .wifi)
    let beaconListener = StubBeaconListener()
    let model = RemoteSessionModel(
      identityService: identityService, peerService: peerService,
      interfaceResolver: { _ in [] },
      interfaceCandidateResolver: { [candidate] },
      beaconListenerFactory: { _, _, _ in beaconListener },
      beaconBroadcaster: { _, _, _, _ in },
      identityStore: IdentityStoreProvider.current, allowsTestSessions: true)
    defer {
      model.stop()
      try? IdentityStoreProvider.current.delete(service: identityService)
      try? IdentityStoreProvider.current.delete(service: peerService)
    }
    let started = expectation(description: "exploration interface listener started")
    let statusToken = model.$status.sink { if $0.contains("en0") { started.fulfill() } }
    model.start(settings: SessionSettings(
      role: .main, interfaceName: "auto", compression: .none,
      maximumInFlight: 1, clipboardSharingEnabled: false))
    model.startExploration()
    wait(for: [started], timeout: 5)

    let peerKey = Data(repeating: 9, count: 32)
    let peerListed = expectation(description: "version mismatch remains visible")
    let peerToken = model.$peers.sink { peers in
      if peers.contains(where: { $0.key == peerKey && !$0.versionMatches }) {
        peerListed.fulfill()
      }
    }
    let beacon = Beacon(
      proto: protocolVersion + 1, role: "secondary", name: "Old Secondary",
      key: peerKey, ready: true)
    beaconListener.offer(beacon, address: "198.51.100.99", interfaceName: "en0")
    wait(for: [peerListed], timeout: 5)
    let mismatchedPeer = try XCTUnwrap(model.peers.first(where: { $0.key == peerKey }))
    XCTAssertFalse(mismatchedPeer.versionMatches)
    XCTAssertTrue(model.isExploring)
    model.cancelExploration()
    withExtendedLifetime(statusToken) {}
    withExtendedLifetime(peerToken) {}
  }

  func testExplorationCompletionThroughConnectAllowsAnotherSearch() throws {
    let identityService = "com.mtkg.macRemote.test.explore-connect.identity.\(UUID().uuidString)"
    let peerService = "com.mtkg.macRemote.test.explore-connect.peer.\(UUID().uuidString)"
    let tcpPort = try unusedPort(type: SOCK_STREAM)
    let model = RemoteSessionModel(
      identityService: identityService, peerService: peerService,
      tcpPort: tcpPort,
      screenPermissionCheck: { false },
      interfaceResolver: { [LinkInterface(name: $0)] },
      interfaceCandidateResolver: { [] }, beaconBroadcaster: { _, _, _, _ in },
      identityStore: IdentityStoreProvider.current, allowsTestSessions: true)
    defer {
      model.stop()
      try? IdentityStoreProvider.current.delete(service: identityService)
      try? IdentityStoreProvider.current.delete(service: peerService)
    }
    let ready = expectation(description: "main session ready")
    let statusToken = model.$status.sink { if $0.contains("lo0") { ready.fulfill() } }
    model.start(settings: SessionSettings(
      role: .main, interfaceName: "lo0", compression: .none,
      maximumInFlight: 1, clipboardSharingEnabled: false))
    wait(for: [ready], timeout: 5)
    model.startExploration()
    XCTAssertTrue(model.isExploring)
    let returnedToPeerList = expectation(description: "failed local connect returns to peer list")
    let connectingToken = model.$connecting.dropFirst().filter { !$0 }.sink { _ in
      returnedToPeerList.fulfill()
    }
    model.connect(to: DiscoveredPeer(
      name: "Secondary", address: "127.0.0.1", interfaceName: "lo0",
      key: Data(repeating: 7, count: 32), ready: true, proto: protocolVersion))
    XCTAssertFalse(model.isExploring)
    wait(for: [returnedToPeerList], timeout: 5)
    model.startExploration()
    XCTAssertTrue(model.isExploring)
    model.cancelExploration()
    withExtendedLifetime(statusToken) {}
    withExtendedLifetime(connectingToken) {}
  }

  func testNoCableAfterExplorationClosesAllExplorationListeners() throws {
    let identityService = "com.mtkg.macRemote.test.explore-no-cable.identity.\(UUID().uuidString)"
    let peerService = "com.mtkg.macRemote.test.explore-no-cable.peer.\(UUID().uuidString)"
    let candidate = NetworkInterfaceCandidate(
      name: "en0", ipv4Addresses: ["198.51.100.45"], isUp: true,
      isWired: true, isWireless: true, kind: .wifi)
    let closed = expectation(description: "Wi-Fi listener closed when auto has no cable")
    let created = expectation(description: "Wi-Fi exploration listener opened")
    let model = RemoteSessionModel(
      identityService: identityService, peerService: peerService,
      screenPermissionCheck: { false }, inputPostingPermissionCheck: { false },
      interfaceResolver: { _ in
        throw NSError(domain: "no-cable", code: 1)
      }, interfaceCandidateResolver: { [candidate] },
      tcpListenerFactory: { interface, _ in
        if interface.name == "en0" { created.fulfill() }
        return StubTCPListener(onClose: { if interface.name == "en0" { closed.fulfill() } })
      }, beaconBroadcaster: { _, _, _, _ in },
      identityStore: IdentityStoreProvider.current, allowsTestSessions: true)
    defer {
      model.stop()
      try? IdentityStoreProvider.current.delete(service: identityService)
      try? IdentityStoreProvider.current.delete(service: peerService)
    }
    model.start(settings: SessionSettings(
      role: .secondary, interfaceName: "auto", compression: .none,
      maximumInFlight: 1, clipboardSharingEnabled: false))
    model.startExploration()
    wait(for: [created], timeout: 5)
    model.cancelExploration()
    wait(for: [closed], timeout: 5)
  }

  func testRepeatedSecondaryAcceptErrorsAreBackedOff() throws {
    let candidate = NetworkInterfaceCandidate(
      name: "en8", ipv4Addresses: ["169.254.1.8"], isUp: true, isWired: true, kind: .usb)
    let lock = NSLock()
    var acceptCount = 0
    let firstAccept = expectation(description: "accept error observed")
    let model = RemoteSessionModel(
      identityService: "com.mtkg.macRemote.test.accept.identity.\(UUID().uuidString)",
      peerService: "com.mtkg.macRemote.test.accept.peer.\(UUID().uuidString)",
      screenPermissionCheck: { false }, inputPostingPermissionCheck: { false },
      interfaceResolver: { _ in [LinkInterface(name: "en8", kind: .usb)] },
      interfaceCandidateResolver: { [candidate] },
      tcpListenerFactory: { _, _ in
        FailingTCPListener {
          lock.lock()
          acceptCount += 1
          let first = acceptCount == 1
          lock.unlock()
          if first { firstAccept.fulfill() }
        }
      }, identityStore: IdentityStoreProvider.current, allowsTestSessions: true)
    defer { model.stop() }
    model.start(settings: SessionSettings(
      role: .secondary, interfaceName: "en8", compression: .none,
      maximumInFlight: 1, clipboardSharingEnabled: false))
    wait(for: [firstAccept], timeout: 5)
    Thread.sleep(forTimeInterval: 1.2)
    lock.lock(); let observedCount = acceptCount; lock.unlock()
    XCTAssertLessThan(observedCount, 6, "accept failures must not spin")
  }

  func testInputPostingPermissionAcceptsEitherPermissionSource() {
    XCTAssertTrue(
      inputPostingPermissionGranted(accessibilityTrusted: true, postEventAccessGranted: false))
    XCTAssertTrue(
      inputPostingPermissionGranted(accessibilityTrusted: false, postEventAccessGranted: true))
    XCTAssertTrue(
      inputPostingPermissionGranted(accessibilityTrusted: true, postEventAccessGranted: true))
    XCTAssertFalse(
      inputPostingPermissionGranted(accessibilityTrusted: false, postEventAccessGranted: false))
  }

  func testPermissionRequestAcceptsAccessibilityPermissionWhenPostEventPromptReturnsFalse() {
    let model = RemoteSessionModel(
      inputPostingPermissionCheck: { true }, inputPostingPermissionRequest: { false },
      identityStore: IdentityStoreProvider.current, allowsTestSessions: true)
    model.requestInputPostingPermission()
    XCTAssertTrue(model.inputPostingPermissionGranted)
    XCTAssertEqual(model.status, L10n.string("キーとマウスの操作を許可済み"))
    model.stop()
  }

  func testSecondaryPermissionPollingUsesInjectedCheckerWithoutTCCRequest() throws {
    let identityService = "com.mtkg.macRemote.test.permission.identity.\(UUID().uuidString)"
    let peerService = "com.mtkg.macRemote.test.permission.peer.\(UUID().uuidString)"
    let beaconPort = try unusedPort(type: SOCK_DGRAM)
    let tcpPort = try unusedPort(type: SOCK_STREAM)
    let lock = NSLock()
    var permission = false
    let model = RemoteSessionModel(
      identityService: identityService, peerService: peerService,
      beaconPort: beaconPort, tcpPort: tcpPort,
      screenPermissionCheck: { false },
      inputPostingPermissionCheck: {
        lock.lock(); defer { lock.unlock() }
        return permission
      },
      inputPostingPermissionRequest: { XCTFail("TCC request must not be called"); return false },
      interfaceResolver: { _ in [] }, allowsTestSessions: true)
    defer {
      model.stop()
      try? IdentityStoreProvider.current.delete(service: identityService)
      try? IdentityStoreProvider.current.delete(service: peerService)
    }
    let becameAllowed = expectation(description: "permission refresh observed injected state")
    let subscription = model.$inputPostingPermissionGranted
      .dropFirst()
      .filter { $0 }
      .sink { _ in becameAllowed.fulfill() }
    model.start(settings: SessionSettings(
      role: .secondary, interfaceName: "auto", compression: .none,
      maximumInFlight: 1, clipboardSharingEnabled: false))
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) {
      lock.lock(); permission = true; lock.unlock()
    }
    wait(for: [becameAllowed], timeout: 3)
    withExtendedLifetime(subscription) {}
  }

  func testEmptyInterfaceInventoryWaitsWithoutSpinningAndStalePeersAreFiltered() throws {
    let identityService = "com.mtkg.macRemote.test.empty.identity.\(UUID().uuidString)"
    let peerService = "com.mtkg.macRemote.test.empty.peer.\(UUID().uuidString)"
    let beaconPort = try unusedPort(type: SOCK_DGRAM)
    let tcpPort = try unusedPort(type: SOCK_STREAM)
    let countLock = NSLock()
    var resolveCount = 0
    let model = RemoteSessionModel(
      identityService: identityService, peerService: peerService,
      beaconPort: beaconPort, tcpPort: tcpPort,
      screenPermissionCheck: { false },
      inputPostingPermissionCheck: { false },
      interfaceResolver: { _ in
        countLock.lock(); resolveCount += 1; countLock.unlock()
        return []
      }, allowsTestSessions: true)
    defer {
      model.stop()
      try? IdentityStoreProvider.current.delete(service: identityService)
      try? IdentityStoreProvider.current.delete(service: peerService)
    }
    model.start(settings: SessionSettings(
      role: .main, interfaceName: "auto", compression: .none,
      maximumInFlight: 1, clipboardSharingEnabled: false))
    let mainQueueResponsive = expectation(description: "empty inventory keeps UI queue responsive")
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) {
      DispatchQueue.main.async { mainQueueResponsive.fulfill() }
    }
    Thread.sleep(forTimeInterval: 1.2)
    wait(for: [mainQueueResponsive], timeout: 1)
    countLock.lock(); let calls = resolveCount; countLock.unlock()
    XCTAssertEqual(calls, 1)
    let oldPeer = DiscoveredPeer(
      name: "Old", address: "169.254.2.1", interfaceName: "en7",
      key: Data(repeating: 1, count: 32), ready: true, proto: protocolVersion)
    let currentPeer = DiscoveredPeer(
      name: "Current", address: "169.254.3.1", interfaceName: "en8",
      key: Data(repeating: 2, count: 32), ready: true, proto: protocolVersion)
    XCTAssertEqual(
      RemoteSessionModel.peersOnCurrentCandidates([oldPeer, currentPeer], candidateNames: ["en8"]),
      [currentPeer])
    let sameIdentityOnTwoInterfaces = [
      DiscoveredPeer(name: "Same", address: "192.0.2.9", interfaceName: "en0",
                     key: Data(repeating: 3, count: 32), ready: true, proto: protocolVersion),
      DiscoveredPeer(name: "Same", address: "169.254.1.9", interfaceName: "bridge0",
                     key: Data(repeating: 3, count: 32), ready: true, proto: protocolVersion),
    ]
    XCTAssertNotEqual(sameIdentityOnTwoInterfaces[0].id, sameIdentityOnTwoInterfaces[1].id)
    XCTAssertEqual(RemoteSessionModel.peersOnCurrentCandidates(
      sameIdentityOnTwoInterfaces, candidateNames: ["bridge0"]), [sameIdentityOnTwoInterfaces[1]])
    XCTAssertEqual(RemoteSessionModel.orderedPeers(sameIdentityOnTwoInterfaces).map(\.interfaceName),
                   ["bridge0", "en0"])
  }

  func testCornerHoverTrackerIsSmallAndPassesClicksThrough() {
    let tracker = CornerHoverTrackingView(frame: CGRect(x: 0, y: 0, width: 140, height: 56))
    tracker.updateTrackingAreas()

    XCTAssertEqual(tracker.bounds.size, CGSize(width: 140, height: 56))
    XCTAssertEqual(tracker.trackingAreas.count, 1)
    XCTAssertTrue(tracker.trackingAreas[0].options.contains(.mouseEnteredAndExited))
    XCTAssertNil(tracker.hitTest(NSPoint(x: 20, y: 20)))
  }

  func testInputReplayerUsesRecordingPosterAndReleasesHeldKey() throws {
    let poster = RecordingCGEventPoster()
    let replayer = InputReplayer(poster: poster)
    replayer.configure(displayID: CGMainDisplayID(), pixelWidth: 1000, pixelHeight: 500)
    try replayer.replay(.key(timestamp: 1, code: 12, isDown: true, flags: 0, isRepeat: true))
    try replayer.replay(
      .flagsChanged(timestamp: 2, code: 55, isDown: true, flags: 0x0010_0000))
    try replayer.replay(
      .pointer(timestamp: 3, kind: .rightDown, x: 100, y: 200, button: 1, clickCount: 1))
    try replayer.replay(
      .pointer(timestamp: 4, kind: .rightDrag, x: 200, y: 250, button: 1, clickCount: 1))
    try replayer.replay(
      .pointer(timestamp: 5, kind: .otherDown, x: 300, y: 300, button: 3, clickCount: 1))
    try replayer.replay(
      .pointer(timestamp: 6, kind: .otherDrag, x: 400, y: 350, button: 3, clickCount: 1))
    try replayer.replay(
      .scroll(timestamp: 7, deltaX: 0, deltaY: 2, isPrecise: true, phase: 2, momentumPhase: 3))
    XCTAssertThrowsError(
      try replayer.replay(
        .pointer(timestamp: 8, kind: .move, x: 1000, y: 500, button: 0, clickCount: 0)))
    replayer.releaseAll(timestamp: 2)
    XCTAssertEqual(poster.events[0].getIntegerValueField(.keyboardEventAutorepeat), 1)
    XCTAssertEqual(poster.events[1].type, .flagsChanged)
    XCTAssertEqual(poster.events[2].type, .rightMouseDown)
    XCTAssertEqual(poster.events[3].type, .rightMouseDragged)
    XCTAssertEqual(poster.events[3].getIntegerValueField(.mouseEventButtonNumber), 1)
    let displayBounds = CGDisplayBounds(CGMainDisplayID())
    XCTAssertEqual(
      poster.events[3].location.x,
      displayBounds.minX + displayBounds.width * 0.2,
      accuracy: 0.01)
    XCTAssertEqual(poster.events[4].type, .otherMouseDown)
    XCTAssertEqual(poster.events[4].getIntegerValueField(.mouseEventButtonNumber), 3)
    XCTAssertEqual(poster.events[5].type, .otherMouseDragged)
    XCTAssertEqual(poster.events[5].getIntegerValueField(.mouseEventButtonNumber), 3)
    XCTAssertEqual(poster.events[6].type, .scrollWheel)
    XCTAssertEqual(poster.events[6].getIntegerValueField(.scrollWheelEventIsContinuous), 1)
    XCTAssertEqual(poster.events.count, 11)
    XCTAssertEqual(poster.events[0].type, .keyDown)
    XCTAssertEqual(poster.events[7].type, .keyUp)
    XCTAssertEqual(poster.events[8].type, .flagsChanged)
    XCTAssertEqual(poster.events[9].type, .rightMouseUp)
    XCTAssertEqual(poster.events[10].type, .otherMouseUp)
  }

  func testVirtualDisplayRuntimeTypesMatchTheWrapper() {
    XCTAssertTrue(MRVirtualDisplayHandle.runtimeSupportsExpectedAPI())
  }

  func testDirtyRectTransformKeepsPixelAndScaledCandidates() {
    let points = CGRect(x: 400, y: 300, width: 50, height: 50)
    let candidates = ScreenCaptureSender.dirtyRectCandidates([points], scale: 2)
    XCTAssertEqual(candidates, [points, CGRect(x: 800, y: 600, width: 100, height: 100)])
  }

  func testVirtualDisplayPointDimensionsUseRequestedScaleWithoutDisplayMode() {
    XCTAssertEqual(
      ScreenCaptureSender.pixelDimension(points: 1512, modePixels: nil, requestedScale: 2), 3024)
    XCTAssertEqual(
      ScreenCaptureSender.pixelDimension(points: 1512, modePixels: 1512, requestedScale: 2), 1512)
  }

  func testMainDisplayRequestNormalizesScaleAndPixelDimensions() throws {
    let retina = try RemoteSessionModel.displayRequest(
      pointWidth: 1512, pointHeight: 982, backingScale: 2, refreshRate: 60)
    XCTAssertEqual(retina.width, 3024)
    XCTAssertEqual(retina.height, 1964)
    XCTAssertEqual(retina.scale, 2)
    let normalized = try RemoteSessionModel.displayRequest(
      pointWidth: 1000, pointHeight: 800, backingScale: 1.5, refreshRate: 360)
    XCTAssertEqual(normalized.scale, 2)
    XCTAssertEqual(normalized.refreshRate, 240)
  }

  func testDisplayLayoutPreservesOriginsAndRestoresOnlyConnectedDisplays() {
    let saved = [
      DisplayOrigin(displayID: 1, origin: CGPoint(x: -1440, y: 0)),
      DisplayOrigin(displayID: 2, origin: CGPoint(x: 0, y: 180)),
      DisplayOrigin(displayID: 3, origin: CGPoint(x: 1920, y: -120)),
    ]
    let shifted = DisplayLayout.shiftedOrigins(saved, virtualDisplayWidth: 3024)
    XCTAssertEqual(shifted.map(\.origin.x), [3024, 4464, 6384])
    XCTAssertEqual(shifted.map(\.origin.y), [0, 180, -120])
    XCTAssertEqual(
      DisplayLayout.originsToRestore(saved, connectedDisplayIDs: [1, 3]).map(\.displayID), [1, 3])
  }

  func testMainFrameStatisticsUpdatesAfterFiveSecondsIndependentOfLogWindow() {
    let start: UInt64 = 10_000
    var stats = MainFrameStatistics(now: start)
    stats.recordFrame(decodeNanoseconds: 2_000_000)
    stats.recordFrame(decodeNanoseconds: 4_000_000)
    stats.recordDisplay(nanoseconds: 3_000_000)
    stats.recordDisplay(nanoseconds: 5_000_000)
    stats.recordAck(nanoseconds: 1_000_000)
    stats.recordAck(nanoseconds: 7_000_000)

    XCTAssertNil(stats.summaryIfReady(now: start + 4_999_999_999))
    var logWindowStart = start
    let now = start + 5_000_000_000
    logWindowStart = now
    let summary = stats.summaryIfReady(now: now)

    XCTAssertEqual(logWindowStart, now)
    XCTAssertEqual(summary?.framesPerSecond, 0.4)
    XCTAssertEqual(summary?.decodeMedian, 3_000_000)
    XCTAssertEqual(summary?.decodeP95, 4_000_000)
    XCTAssertEqual(summary?.displayMedian, 4_000_000)
    XCTAssertEqual(summary?.displayP95, 5_000_000)
    XCTAssertEqual(summary?.ackMedian, 4_000_000)
    XCTAssertEqual(summary?.ackP95, 7_000_000)
    XCTAssertNil(stats.summaryIfReady(now: start + 5_000_000_001))
  }

  func testAppSettingsClampsInvalidCompressionAndInFlightValues() {
    let suite = "com.mtkg.macRemote.tests.settings.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(-1, forKey: "compression")
    defaults.set(400, forKey: "maximumInFlight")
    defaults.set(47, forKey: "hevcBitrateMbps")
    let settings = AppSettings(defaults: defaults)
    XCTAssertEqual(settings.compression, .automatic)
    XCTAssertEqual(settings.maximumInFlight, 3)
    XCTAssertEqual(settings.snapshot.hevcBitrateMbps, 0)
    XCTAssertFalse(settings.showStatisticsOverlay)
    XCTAssertTrue(settings.clipboardSharingEnabled)
    XCTAssertTrue(settings.audioSharingEnabled)
    XCTAssertEqual(settings.interfaceName, NetworkInterfaceSelection.automaticName)
    settings.clipboardSharingEnabled = false
    XCTAssertFalse(AppSettings(defaults: defaults).clipboardSharingEnabled)
    settings.audioSharingEnabled = false
    XCTAssertFalse(AppSettings(defaults: defaults).audioSharingEnabled)
    defaults.set(256, forKey: "compression")
    XCTAssertEqual(AppSettings(defaults: defaults).compression, .automatic)
    defaults.set("bridge0", forKey: "interfaceName")
    XCTAssertEqual(AppSettings(defaults: defaults).interfaceName, "bridge0")
    XCTAssertEqual(defaults.string(forKey: "interfaceName"), "bridge0")
    defaults.set("en7", forKey: "interfaceName")
    XCTAssertEqual(AppSettings(defaults: defaults).interfaceName, "en7")
  }

  func testAppSettingsMigratesLegacyBridgeOnlyOnce() {
    let suite = "com.mtkg.macRemote.tests.migration.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set("bridge0", forKey: "interfaceName")
    XCTAssertEqual(AppSettings(defaults: defaults).interfaceName, "auto")
    XCTAssertTrue(defaults.bool(forKey: "didMigrateBridge0ToAuto"))
    defaults.set("bridge0", forKey: "interfaceName")
    XCTAssertEqual(AppSettings(defaults: defaults).interfaceName, "bridge0")
  }

  func testUpdateCompressionDoesNotChangeSecondarySettings() {
    let model = RemoteSessionModel(
      screenPermissionCheck: { false }, inputPostingPermissionCheck: { false },
      interfaceResolver: { _ in [] }, interfaceCandidateResolver: { [] },
      allowsTestSessions: true)
    model.start(settings: SessionSettings(role: .secondary, interfaceName: "auto",
      compression: .none, maximumInFlight: 1, clipboardSharingEnabled: false,
      hevcBitrateMbps: 20))
    model.updateCompression(.hevc, bitRateMbps: 100, maximumInFlight: 3)
    let applied = expectation(description: "main queue processes the role guard")
    DispatchQueue.main.async { applied.fulfill() }
    wait(for: [applied], timeout: 2)
    XCTAssertEqual(model.settings.role, .secondary)
    XCTAssertEqual(model.settings.compression, .none)
    XCTAssertEqual(model.settings.hevcBitrateMbps, 20)
    XCTAssertEqual(model.settings.maximumInFlight, 1)
    model.stop()
  }

  func testAppSettingsBindingsUsePublishedValuesImmediately() {
    let suite = "com.mtkg.macRemote.tests.settings-binding.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let appSettings = AppSettings(defaults: defaults)
    let model = RemoteSessionModel(
      screenPermissionCheck: { false }, inputPostingPermissionCheck: { false },
      interfaceResolver: { _ in [] }, interfaceCandidateResolver: { [] })
    model.start(settings: appSettings.snapshot)
    let subscriptions = appSettings.bind(to: model, refreshInterfaceOptions: false)
    let changesApplied = expectation(description: "published setting values apply synchronously")
    DispatchQueue.main.async {
      appSettings.role = .secondary
      XCTAssertEqual(model.settings.role, .secondary)
      appSettings.role = .main
      XCTAssertEqual(model.settings.role, .main)
      appSettings.compression = .hevc
      XCTAssertEqual(model.settings.compression, .hevc)
      appSettings.hevcBitrateMbps = 100
      XCTAssertEqual(model.settings.hevcBitrateMbps, 100)
      appSettings.maximumInFlight = 1
      XCTAssertEqual(model.settings.maximumInFlight, 1)
      appSettings.audioSharingEnabled = false
      XCTAssertFalse(model.settings.audioSharingEnabled)
      model.stop()
      changesApplied.fulfill()
    }
    wait(for: [changesApplied], timeout: 3)
    withExtendedLifetime(subscriptions) {}
  }

  func testDisplaySurfacesUseAlignedP3Buffers() throws {
    let stream = try StreamStart(width: 67, height: 65, compression: .none)
    let pool = try IOSurfaceFramePool(stream: stream)
    XCTAssertEqual(pool.surfaces.count, 4)
    for surface in pool.surfaces {
      XCTAssertEqual(IOSurfaceGetBytesPerRow(surface) % 64, 0)
      XCTAssertNotNil(IOSurfaceCopyValue(surface, kIOSurfaceColorSpace))
    }
  }

  func testPeerProtocolVersionMismatchIsNotConnectable() {
    let peer = DiscoveredPeer(
      name: "Secondary", address: "127.0.0.1", interfaceName: "lo0",
      key: Data(repeating: 1, count: 32), ready: true, proto: protocolVersion + 1)
    XCTAssertFalse(peer.versionMatches)
  }

  func testSecondaryStartBroadcastsAndListensOnLoopbackWithInjectedPorts() throws {
    let interface = LinkInterface(name: "lo0")
    try interface.validate()
    let beaconPort = try unusedPort(type: SOCK_DGRAM)
    let tcpPort = try unusedPort(type: SOCK_STREAM)
    XCTAssertNotEqual(beaconPort, Discovery.port)
    XCTAssertNotEqual(tcpPort, Discovery.tcpPort)
    let identityService = "com.mtkg.macRemote.test.identity.\(UUID().uuidString)"
    let peerService = "com.mtkg.macRemote.test.peer.\(UUID().uuidString)"
    let beaconListener = try BeaconListener(interface: interface, port: beaconPort)
    let model = RemoteSessionModel(
      identityService: identityService,
      peerService: peerService,
      beaconPort: beaconPort,
      tcpPort: tcpPort,
      beaconDestinationAddress: "127.0.0.1",
      screenPermissionCheck: { false },
      identityStore: IdentityStoreProvider.current,
      allowsTestSessions: true)
    defer {
      model.stop()
      beaconListener.close()
      try? IdentityStoreProvider.current.delete(service: identityService)
      try? IdentityStoreProvider.current.delete(service: peerService)
    }

    model.start(
      settings: SessionSettings(
        role: .secondary, interfaceName: "lo0", compression: .none, maximumInFlight: 2,
        clipboardSharingEnabled: true))

    let datagram = try XCTUnwrap(beaconListener.receiveDatagram(timeout: 5))
    let beacon = try Discovery.decodeBeacon(datagram.data, ownKey: nil, sourceIsLocal: false)
    XCTAssertEqual(beacon.role, "secondary")
    XCTAssertEqual(beacon.ready, false)
    XCTAssertEqual(datagram.interfaceIndex, interface.index)
    let connection = try connectOnBackground(port: tcpPort, interface: interface)
    connection.close()
    model.stop()

    XCTAssertThrowsError(try connectOnBackground(port: tcpPort, interface: interface))
    XCTAssertNil(try beaconListener.receiveDatagram(timeout: 1.2))
  }

  private func connectOnBackground(port: UInt16, interface: LinkInterface) throws -> SocketTransport
  {
    let semaphore = DispatchSemaphore(value: 0)
    let resultLock = NSLock()
    var result: Result<SocketTransport, Error>!
    DispatchQueue.global().async {
      let connection = Result {
        try SocketTransport.connect(host: "127.0.0.1", port: port, interface: interface)
      }
      resultLock.lock()
      result = connection
      resultLock.unlock()
      semaphore.signal()
    }
    guard semaphore.wait(timeout: .now() + 3) == .success else {
      throw NSError(domain: "RemoteSessionModelTests", code: 1)
    }
    resultLock.lock()
    defer { resultLock.unlock() }
    return try result.get()
  }

  private func unusedPort(type: Int32) throws -> UInt16 {
    for _ in 0..<100 {
      let candidate = UInt16.random(in: 20_000...49_000)
      let descriptor = socket(AF_INET, type, 0)
      guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
      var address = sockaddr_in()
      address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
      address.sin_family = sa_family_t(AF_INET)
      address.sin_addr = in_addr(s_addr: in_addr_t(0))
      address.sin_port = candidate.bigEndian
      let bindResult = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
      }
      Darwin.close(descriptor)
      if bindResult == 0 { return candidate }
    }
    throw NSError(domain: "RemoteSessionModelTests", code: 2)
  }

  private final class FakeAudioBackend: SystemAudioDeviceBackend {
    struct Device {
      var mute: [UInt32: Float] = [:]
      var volume: [UInt32: Float] = [:]
      var failWrites = false
    }
    var devices: [String: Device] = [:]
    var defaultUID: String?
    var systemChange: (() -> Void)?
    var deviceChange: (() -> Void)?
    var observedDevice: String?

    func defaultOutputDeviceUID() -> String? { defaultUID }
    func controlValues(_ control: AudioOutputControl, deviceUID: String) -> [UInt32: Float]? {
      guard let device = devices[deviceUID] else { return nil }
      return control == .mute ? device.mute : device.volume
    }
    func setControlValue(
      _ value: Float, control: AudioOutputControl, element: UInt32, deviceUID: String
    ) -> Bool {
      guard var device = devices[deviceUID], !device.failWrites else { return false }
      switch control {
      case .mute:
        guard device.mute[element] != nil else { return false }
        device.mute[element] = value
      case .volume:
        guard device.volume[element] != nil else { return false }
        device.volume[element] = value
      }
      devices[deviceUID] = device
      return true
    }
    func startSystemObserving(_ onChange: @escaping () -> Void) { systemChange = onChange }
    func stopSystemObserving() { systemChange = nil }
    func startDeviceObserving(deviceUID: String, onChange: @escaping () -> Void) {
      observedDevice = deviceUID
      deviceChange = onChange
    }
    func stopDeviceObserving() {
      observedDevice = nil
      deviceChange = nil
    }
  }

  private func makeAudioDefaults() -> (UserDefaults, String) {
    let suite = "com.mtkg.macRemote.tests.audio-mute.\(UUID().uuidString)"
    return (UserDefaults(suiteName: suite)!, suite)
  }

  func testSystemAudioMuteControllerMutesRestoresAndFallsBackToVolume() {
    let (defaults, suite) = makeAudioDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }
    let backend = FakeAudioBackend()
    backend.devices["built-in"] = .init(mute: [0: 0], volume: [0: 0.6])
    backend.devices["hdmi"] = .init(volume: [0: 0.75])
    backend.defaultUID = "built-in"
    let controller = SystemAudioMuteController(backend: backend, defaults: defaults)

    controller.beginMuting()
    XCTAssertEqual(backend.devices["built-in"]?.mute[0], 1)
    XCTAssertNotNil(defaults.data(forKey: SystemAudioMuteController.pendingRestoreDefaultsKey))
    controller.endMuting()
    XCTAssertEqual(backend.devices["built-in"]?.mute[0], 0)
    XCTAssertNil(defaults.data(forKey: SystemAudioMuteController.pendingRestoreDefaultsKey))

    backend.defaultUID = "hdmi"
    controller.beginMuting()
    XCTAssertEqual(backend.devices["hdmi"]?.volume[0], 0)
    controller.endMuting()
    XCTAssertEqual(backend.devices["hdmi"]?.volume[0], 0.75)
    XCTAssertNil(defaults.data(forKey: SystemAudioMuteController.pendingRestoreDefaultsKey))
  }

  func testSystemAudioMuteControllerLeavesHandChangedControlsAndIgnoresStaleNotifications() {
    let (defaults, suite) = makeAudioDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }
    let backend = FakeAudioBackend()
    backend.devices["hdmi"] = .init(volume: [0: 0.8])
    backend.defaultUID = "hdmi"
    let controller = SystemAudioMuteController(backend: backend, defaults: defaults)

    controller.beginMuting()
    let staleNotification = backend.deviceChange
    controller.endMuting()
    controller.beginMuting()
    // A notification from the earlier observation must not cancel the current restore.
    staleNotification?()
    controller.waitForPendingWork()
    controller.endMuting()
    XCTAssertEqual(backend.devices["hdmi"]?.volume[0], 0.8)

    controller.beginMuting()
    backend.devices["hdmi"]?.volume[0] = 0.35
    backend.deviceChange?()
    controller.waitForPendingWork()
    controller.endMuting()
    XCTAssertEqual(backend.devices["hdmi"]?.volume[0], 0.35)
    XCTAssertNil(defaults.data(forKey: SystemAudioMuteController.pendingRestoreDefaultsKey))
  }

  func testSystemAudioMuteControllerRestoresEachChannelAndOnlyUnchangedOnes() {
    let (defaults, suite) = makeAudioDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }
    let backend = FakeAudioBackend()
    backend.devices["usb"] = .init(volume: [1: 0.7, 2: 0.4])
    backend.defaultUID = "usb"
    let controller = SystemAudioMuteController(backend: backend, defaults: defaults)

    controller.beginMuting()
    XCTAssertEqual(backend.devices["usb"]?.volume, [1: 0, 2: 0])
    controller.endMuting()
    XCTAssertEqual(backend.devices["usb"]?.volume, [1: 0.7, 2: 0.4])

    controller.beginMuting()
    backend.devices["usb"]?.volume[2] = 0.9
    backend.deviceChange?()
    controller.waitForPendingWork()
    controller.endMuting()
    XCTAssertEqual(backend.devices["usb"]?.volume, [1: 0.7, 2: 0.9])
  }

  func testSystemAudioMuteControllerKeepsAndRetriesRestoresThatFail() {
    let (defaults, suite) = makeAudioDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }
    let backend = FakeAudioBackend()
    backend.devices["headphones"] = .init(mute: [0: 0])
    backend.defaultUID = "headphones"
    let controller = SystemAudioMuteController(backend: backend, defaults: defaults)

    controller.beginMuting()
    let unplugged = backend.devices.removeValue(forKey: "headphones")
    backend.defaultUID = nil
    controller.endMuting()
    XCTAssertNotNil(defaults.data(forKey: SystemAudioMuteController.pendingRestoreDefaultsKey))

    backend.devices["headphones"] = unplugged
    backend.devices["headphones"]?.failWrites = true
    backend.systemChange?()
    controller.waitForPendingWork()
    XCTAssertEqual(backend.devices["headphones"]?.mute[0], 1)
    XCTAssertNotNil(defaults.data(forKey: SystemAudioMuteController.pendingRestoreDefaultsKey))

    backend.devices["headphones"]?.failWrites = false
    backend.systemChange?()
    controller.waitForPendingWork()
    XCTAssertEqual(backend.devices["headphones"]?.mute[0], 0)
    XCTAssertNil(defaults.data(forKey: SystemAudioMuteController.pendingRestoreDefaultsKey))
  }

  func testSystemAudioMuteControllerFollowsDefaultOutputEvenWhenFirstAlreadySilent() {
    let (defaults, suite) = makeAudioDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }
    let backend = FakeAudioBackend()
    backend.devices["hdmi"] = .init(volume: [0: 0])
    backend.devices["built-in"] = .init(mute: [0: 0])
    backend.defaultUID = "hdmi"
    let controller = SystemAudioMuteController(backend: backend, defaults: defaults)

    controller.beginMuting()
    XCTAssertNil(defaults.data(forKey: SystemAudioMuteController.pendingRestoreDefaultsKey))
    backend.defaultUID = "built-in"
    backend.systemChange?()
    controller.waitForPendingWork()
    XCTAssertEqual(backend.devices["built-in"]?.mute[0], 1)

    // Switching away restores the device that is no longer the output.
    backend.defaultUID = "hdmi"
    backend.systemChange?()
    controller.waitForPendingWork()
    XCTAssertEqual(backend.devices["built-in"]?.mute[0], 0)
    controller.endMuting()
    XCTAssertNil(defaults.data(forKey: SystemAudioMuteController.pendingRestoreDefaultsKey))
  }

  func testSystemAudioMuteControllerRestoresAfterAbnormalExitUnlessChanged() {
    let (defaults, suite) = makeAudioDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }
    let backend = FakeAudioBackend()
    backend.devices["built-in"] = .init(mute: [0: 0])
    backend.devices["hdmi"] = .init(volume: [0: 0.9])
    backend.defaultUID = "built-in"
    SystemAudioMuteController(backend: backend, defaults: defaults).beginMuting()
    backend.defaultUID = "hdmi"
    let second = SystemAudioMuteController(backend: backend, defaults: defaults)
    second.beginMuting()
    XCTAssertEqual(backend.devices["hdmi"]?.volume[0], 0)
    backend.devices["hdmi"]?.volume[0] = 0.45

    let relaunched = SystemAudioMuteController(backend: backend, defaults: defaults)
    relaunched.restorePendingOnLaunch()
    XCTAssertEqual(backend.devices["built-in"]?.mute[0], 0)
    XCTAssertEqual(backend.devices["hdmi"]?.volume[0], 0.45)
    XCTAssertNil(defaults.data(forKey: SystemAudioMuteController.pendingRestoreDefaultsKey))
  }
}
