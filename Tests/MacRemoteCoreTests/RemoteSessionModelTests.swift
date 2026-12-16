import Darwin
import Foundation
import IOSurface
import MacRemoteVirtualDisplay
import XCTest

@testable import MacRemote
@testable import MacRemoteCore

final class RemoteSessionModelTests: MemoryStoreTestCase {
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
    let settings = AppSettings(defaults: defaults)
    XCTAssertEqual(settings.compression, .none)
    XCTAssertEqual(settings.maximumInFlight, 3)
    defaults.set(256, forKey: "compression")
    XCTAssertEqual(AppSettings(defaults: defaults).compression, .none)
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
        role: .secondary, interfaceName: "lo0", compression: .none, maximumInFlight: 2))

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
}
