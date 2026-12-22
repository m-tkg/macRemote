import KunUpdateKit
import XCTest

@testable import MacRemote
@testable import MacRemoteCore

final class SessionTakeoverTests: XCTestCase {
  func testTakeoverMessageRoundTripsAndRejectsExtraBytes() throws {
    XCTAssertEqual(try ControlMessage.decode(ControlMessage.takeover.encoded), .takeover)
    XCTAssertThrowsError(try ControlMessage.decode(Data([21, 0])))
    XCTAssertEqual(
      try ControlMessage.decode(ControlMessage.bye(ControlMessage.takeoverByeReason).encoded),
      .bye("takeover"))
  }

  func testBusyPeerCanOnlyBeTakenOverWhenTheVersionMatches() {
    func peer(ready: Bool, busy: Bool, proto: UInt16 = protocolVersion) -> DiscoveredPeer {
      DiscoveredPeer(
        name: "Peer", address: "192.0.2.10", interfaceName: "en0", key: Data(repeating: 1, count: 32),
        ready: ready, proto: proto, busy: busy)
    }
    // A busy Mac advertises not ready so that older versions keep it disabled.
    XCTAssertFalse(peer(ready: false, busy: true).canConnect)
    XCTAssertTrue(peer(ready: false, busy: true).canTakeOver)
    XCTAssertFalse(peer(ready: false, busy: true, proto: protocolVersion &+ 1).canTakeOver)
    XCTAssertTrue(peer(ready: true, busy: false).canConnect)
    XCTAssertFalse(peer(ready: true, busy: false).canTakeOver)
  }

  @MainActor
  func testUpdateEndsTheSessionAndWaitsForItToClose() async {
    var active = true
    var endCount = 0
    let coordinator = UpdateCoordinator(
      updateService: UpdateService { ReleaseInfo(tagName: "v9.9.9", htmlUrl: "https://example.invalid") },
      currentVersion: "1.0.0",
      isSessionActive: { active },
      endSession: {
        endCount += 1
        Task { @MainActor in
          try? await Task.sleep(for: .milliseconds(200))
          active = false
        }
      })
    await coordinator.endSessionBeforeUpdate()
    XCTAssertEqual(endCount, 1)
    XCTAssertFalse(active)

    // Without a session nothing is ended.
    await coordinator.endSessionBeforeUpdate()
    XCTAssertEqual(endCount, 1)
  }

  @MainActor
  func testUpdateGivesUpWaitingWhenTheSessionDoesNotClose() async {
    let coordinator = UpdateCoordinator(
      updateService: UpdateService { ReleaseInfo(tagName: "v9.9.9", htmlUrl: "https://example.invalid") },
      currentVersion: "1.0.0",
      isSessionActive: { true },
      endSession: {})
    let clock = ContinuousClock()
    let start = clock.now
    await coordinator.endSessionBeforeUpdate(timeout: .milliseconds(300))
    XCTAssertLessThan(clock.now - start, .seconds(2))
  }
}
