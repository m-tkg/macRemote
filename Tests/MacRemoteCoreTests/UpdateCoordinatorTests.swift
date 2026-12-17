import KunUpdateKit
import XCTest
@testable import MacRemote

@MainActor
final class UpdateCoordinatorTests: XCTestCase {
  func testNewerReleaseUpdatesStateAndMenuTitleWithoutNetwork() async {
    let release = ReleaseInfo(tagName: "v1.2.0", htmlUrl: "https://example.invalid/release")
    let service = UpdateService { release }
    let coordinator = UpdateCoordinator(updateService: service, currentVersion: "1.1.0")

    await coordinator.checkNow()

    XCTAssertEqual(coordinator.checkState, .updateAvailable(release))
    XCTAssertEqual(coordinator.availableRelease, release)
    XCTAssertEqual(coordinator.menuTitle, L10n.format("新しいバージョン %@ に更新…", "v1.2.0"))
    XCTAssertFalse(coordinator.isChecking)
  }

  func testCurrentReleaseClearsPreviouslyAvailableRelease() async {
    let newer = ReleaseInfo(tagName: "v1.2.0", htmlUrl: "https://example.invalid/newer")
    let current = ReleaseInfo(tagName: "v1.1.0", htmlUrl: "https://example.invalid/current")
    let sequence = ReleaseSequence([newer, current])
    let service = UpdateService { try await sequence.next() }
    let coordinator = UpdateCoordinator(updateService: service, currentVersion: "1.1.0")

    await coordinator.checkNow()
    XCTAssertEqual(coordinator.availableRelease, newer)

    await coordinator.checkNow()

    XCTAssertEqual(coordinator.checkState, .upToDate)
    XCTAssertNil(coordinator.availableRelease)
    XCTAssertEqual(coordinator.menuTitle, L10n.string("アップデートを確認…"))
  }

  func testFetchFailureMovesToFailedState() async {
    let service = UpdateService { throw StubError.failed }
    let coordinator = UpdateCoordinator(updateService: service, currentVersion: "1.1.0")

    await coordinator.checkNow()

    XCTAssertEqual(coordinator.checkState, .failed)
    XCTAssertNil(coordinator.availableRelease)
    XCTAssertFalse(coordinator.isChecking)
  }

  func testAccessoryPolicyRestoresOnlyWhenNoNormalWindowIsVisible() {
    XCTAssertTrue(UpdateCoordinator.shouldRestoreAccessory(
      previousPolicy: .accessory, hasVisibleNormalWindow: false))
    XCTAssertFalse(UpdateCoordinator.shouldRestoreAccessory(
      previousPolicy: .accessory, hasVisibleNormalWindow: true))
    XCTAssertFalse(UpdateCoordinator.shouldRestoreAccessory(
      previousPolicy: .regular, hasVisibleNormalWindow: false))
  }

  func testManualCheckJoinsSilentCheckAndDialogCannotBePresentedTwice() async {
    let release = ReleaseInfo(tagName: "v1.2.0", htmlUrl: "https://example.invalid/release")
    let fetchGate = FetchGate(release: release)
    let fetchCount = CallCounter()
    let dialogGate = AsyncGate()
    let dialogStarted = expectation(description: "update dialog shown")
    var dialogCount = 0
    var coordinator: UpdateCoordinator!
    let service = UpdateService {
      await fetchCount.increment()
      return try await fetchGate.fetch()
    }
    coordinator = UpdateCoordinator(
      updateService: service,
      currentVersion: "1.1.0",
      dialogHandler: { dialog in
        dialogCount += 1
        XCTAssertEqual(
          dialog,
          .updateAvailable(release, currentVersion: "1.1.0", connectionWillEnd: false))
        XCTAssertTrue(coordinator.isPresentingDialog)
        dialogStarted.fulfill()
        await coordinator.checkNow(interactive: true)
        await dialogGate.wait()
        return .cancel
      })

    let silentCheck = Task { await coordinator.checkNow() }
    await fetchGate.waitUntilStarted()
    let manualCheck = Task { await coordinator.checkNow(interactive: true) }
    while !coordinator.isManualResultPending { await Task.yield() }
    await fetchGate.finish()
    await fulfillment(of: [dialogStarted], timeout: 2)

    XCTAssertTrue(coordinator.isPresentingDialog)
    XCTAssertFalse(coordinator.isChecking)
    await coordinator.checkNow(interactive: false)
    let numberOfFetches = await fetchCount.value()
    XCTAssertEqual(numberOfFetches, 1)
    XCTAssertEqual(dialogCount, 1)

    await dialogGate.open()
    await silentCheck.value
    await manualCheck.value
    XCTAssertFalse(coordinator.isPresentingDialog)
    XCTAssertEqual(dialogCount, 1)
  }
}

private actor ReleaseSequence {
  private var releases: [ReleaseInfo]

  init(_ releases: [ReleaseInfo]) { self.releases = releases }

  func next() throws -> ReleaseInfo {
    guard !releases.isEmpty else { throw StubError.failed }
    return releases.removeFirst()
  }
}

private actor FetchGate {
  private let release: ReleaseInfo
  private var fetchContinuation: CheckedContinuation<ReleaseInfo, Error>?
  private var startedContinuation: CheckedContinuation<Void, Never>?
  private var hasStarted = false

  init(release: ReleaseInfo) { self.release = release }

  func fetch() async throws -> ReleaseInfo {
    try await withCheckedThrowingContinuation { continuation in
      fetchContinuation = continuation
      hasStarted = true
      startedContinuation?.resume()
      startedContinuation = nil
    }
  }

  func waitUntilStarted() async {
    guard !hasStarted else { return }
    await withCheckedContinuation { startedContinuation = $0 }
  }

  func finish() {
    fetchContinuation?.resume(returning: release)
    fetchContinuation = nil
  }
}

private actor CallCounter {
  private var count = 0
  func increment() { count += 1 }
  func value() -> Int { count }
}

private actor AsyncGate {
  private var continuation: CheckedContinuation<Void, Never>?
  private var isOpen = false

  func wait() async {
    guard !isOpen else { return }
    await withCheckedContinuation { continuation = $0 }
  }

  func open() {
    isOpen = true
    continuation?.resume()
    continuation = nil
  }
}

private enum StubError: Error {
  case failed
}
