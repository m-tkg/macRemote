import AppKit
import Observation
import KunAppKit
import KunUpdateKit

private final class UpdateCoordinatorCleanup: @unchecked Sendable {
  private var timer: Timer?
  private var notificationCenter: NotificationCenter?
  private var observer: NSObjectProtocol?

  func set(timer: Timer) { self.timer = timer }

  func set(observer: NSObjectProtocol, in notificationCenter: NotificationCenter) {
    self.notificationCenter = notificationCenter
    self.observer = observer
  }

  func cleanUp() {
    let action = UpdateCoordinatorCleanupAction(
      timer: timer, notificationCenter: notificationCenter, observer: observer)
    timer = nil
    notificationCenter = nil
    observer = nil
    if Thread.isMainThread {
      action.run()
    } else {
      DispatchQueue.main.async { action.run() }
    }
  }
}

private final class UpdateCoordinatorCleanupAction: @unchecked Sendable {
  private let timer: Timer?
  private let notificationCenter: NotificationCenter?
  private let observer: NSObjectProtocol?

  init(timer: Timer?, notificationCenter: NotificationCenter?, observer: NSObjectProtocol?) {
    self.timer = timer
    self.notificationCenter = notificationCenter
    self.observer = observer
  }

  func run() {
    timer?.invalidate()
    if let observer { notificationCenter?.removeObserver(observer) }
  }
}

@MainActor
@Observable
final class UpdateCoordinator {
  enum CheckState: Equatable {
    case idle
    case checking
    case upToDate
    case updateAvailable(ReleaseInfo)
    case failed
  }

  enum Dialog: Equatable {
    case updateAvailable(ReleaseInfo, currentVersion: String, connectionWillEnd: Bool)
    case message(title: String, message: String)
  }

  enum DialogAction {
    case update
    case openReleasePage
    case cancel
    case dismiss
  }

  typealias DialogHandler = @MainActor (Dialog) async -> DialogAction

  @ObservationIgnored private let updateService: UpdateService
  @ObservationIgnored private let isSessionActive: () -> Bool
  @ObservationIgnored private let endSession: () -> Void
  @ObservationIgnored private let dialogHandler: DialogHandler
  @ObservationIgnored private let cleanup = UpdateCoordinatorCleanup()
  @ObservationIgnored private lazy var selfUpdater = SelfUpdater(appName: "MacRemote")
  @ObservationIgnored private var didStart = false
  @ObservationIgnored private var inFlightCheck: Task<Void, Never>?
  @ObservationIgnored private var shouldPresentResult = false

  private(set) var checkState: CheckState = .idle
  private(set) var availableRelease: ReleaseInfo?
  private(set) var isChecking = false
  private(set) var isManualResultPending = false
  private(set) var isPresentingDialog = false
  private(set) var isUpdating = false

  let currentVersion: String

  init(
    updateService: UpdateService = UpdateService(),
    currentVersion: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
      as? String ?? "0.1.0",
    isSessionActive: @escaping () -> Bool = { false },
    endSession: @escaping () -> Void = {},
    dialogHandler: DialogHandler? = nil
  ) {
    self.updateService = updateService
    self.currentVersion = currentVersion
    self.isSessionActive = isSessionActive
    self.endSession = endSession
    self.dialogHandler = dialogHandler ?? { dialog in
      await Self.presentSystemDialog(dialog)
    }
  }

  deinit {
    cleanup.cleanUp()
  }

  var menuTitle: String {
    if let availableRelease {
      return L10n.format("新しいバージョン %@ に更新…", availableRelease.tagName)
    }
    return L10n.string("アップデートを確認…")
  }

  func start() {
    guard !didStart else { return }
    didStart = true
    Task { await checkNow(interactive: false) }
    scheduleUpdateChecks()
  }

  func checkForUpdates() {
    guard !isUpdating, !isPresentingDialog else { return }
    Task { await checkNow(interactive: true) }
  }

  /// Dialog-free, injectable entry point used by tests and silent scheduled checks.
  func checkNow(interactive: Bool = false) async {
    guard !isUpdating, !isPresentingDialog else { return }
    if interactive {
      shouldPresentResult = true
      isManualResultPending = true
    }

    if let inFlightCheck {
      await inFlightCheck.value
      return
    }

    isChecking = true
    checkState = .checking
    let task = Task { @MainActor [weak self] in
      guard let self else { return }
      await self.performCheck()
    }
    inFlightCheck = task
    await task.value
  }

  private func performCheck() async {
    defer {
      isChecking = false
      shouldPresentResult = false
      isManualResultPending = false
      inFlightCheck = nil
    }

    var dialog: Dialog?
    do {
      let release = try await updateService.fetchLatestRelease()
      if VersionComparator.isNewer(tag: release.tagName, than: currentVersion) {
        availableRelease = release
        checkState = .updateAvailable(release)
        if shouldPresentResult {
          dialog = .updateAvailable(
            release,
            currentVersion: currentVersion,
            connectionWillEnd: isSessionActive())
        }
      } else {
        availableRelease = nil
        checkState = .upToDate
        if shouldPresentResult {
          dialog = .message(
            title: L10n.string("最新です"),
            message: L10n.format("現在のバージョン %@ が最新です。", currentVersion))
        }
      }
    } catch {
      checkState = .failed
      if shouldPresentResult {
        dialog = .message(
          title: L10n.string("アップデートの確認に失敗しました"),
          message: error.localizedDescription)
      }
    }

    isChecking = false
    guard let dialog else { return }
    isPresentingDialog = true
    let action = await dialogHandler(dialog)
    isPresentingDialog = false

    guard case .updateAvailable(let release, _, _) = dialog else { return }
    switch action {
    case .update:
      await performUpdate(to: release)
    case .openReleasePage:
      if let url = URL(string: release.htmlUrl) { NSWorkspace.shared.open(url) }
    case .cancel, .dismiss:
      break
    }
  }

  private func scheduleUpdateChecks() {
    let timer = Timer.scheduledTimer(
      withTimeInterval: KunUpdateSchedule.checkInterval, repeats: true
    ) { [weak self] _ in
      Task { @MainActor [weak self] in
        guard let self else { return }
        await self.checkNow(interactive: false)
      }
    }
    timer.tolerance = KunUpdateSchedule.checkIntervalTolerance
    cleanup.set(timer: timer)

    let notificationCenter = NSWorkspace.shared.notificationCenter
    let observer = notificationCenter.addObserver(
      forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in
        guard let self else { return }
        await self.checkNow(interactive: false)
      }
    }
    cleanup.set(observer: observer, in: notificationCenter)
  }

  private func performUpdate(to release: ReleaseInfo) async {
    isUpdating = true
    await endSessionBeforeUpdate()
    do {
      try await selfUpdater.performUpdate(to: release)
    } catch {
      isUpdating = false
      await presentMessage(
        title: L10n.string("アップデートに失敗しました"),
        message: localizedUpdateError(error))
    }
  }

  /// Ends a live session and waits for it to close, so the updater quits a Mac that is not
  /// sending or receiving a screen.
  func endSessionBeforeUpdate(timeout: Duration = .seconds(5)) async {
    guard isSessionActive() else { return }
    endSession()
    let clock = ContinuousClock()
    let deadline = clock.now + timeout
    while isSessionActive(), clock.now < deadline {
      try? await Task.sleep(for: .milliseconds(100))
    }
  }

  private func localizedUpdateError(_ error: Error) -> String {
    guard let error = error as? ReleaseDownloader.DownloadError else {
      return error.localizedDescription
    }
    switch error {
    case .noZipAsset:
      return L10n.string("リリースに更新用 zip ファイルがありません。")
    case .httpError(let status):
      return L10n.format("更新ファイルのダウンロードに失敗しました（HTTP %d）。", Int32(status))
    }
  }

  private func presentMessage(title: String, message: String) async {
    isPresentingDialog = true
    _ = await dialogHandler(.message(title: title, message: message))
    isPresentingDialog = false
  }

  private static func presentSystemDialog(_ dialog: Dialog) async -> DialogAction {
    let alert = NSAlert()
    alert.alertStyle = .informational
    switch dialog {
    case .updateAvailable(let release, let currentVersion, let connectionWillEnd):
      alert.messageText = L10n.format("新しいバージョン %@ があります", release.tagName)
      let impact = connectionWillEnd
        ? L10n.string("更新すると接続が切断され、アプリが再起動します。")
        : L10n.string("更新するとアプリが再起動します。")
      alert.informativeText = L10n.format("現在のバージョン: %@", currentVersion)
        + "\n" + impact
      alert.addButton(withTitle: L10n.string("更新"))
      alert.addButton(withTitle: L10n.string("リリースページを開く"))
      alert.addButton(withTitle: L10n.string("キャンセル"))
    case .message(let title, let message):
      alert.messageText = title
      alert.informativeText = message
      alert.addButton(withTitle: L10n.string("閉じる"))
    }

    let previousPolicy = NSApp.activationPolicy()
    if previousPolicy == .accessory { NSApp.setActivationPolicy(.regular) }
    let alertWindow = alert.window
    alertWindow.level = .modalPanel
    NSApp.activate()
    let response = alert.runModal()
    let hasVisibleNormalWindow = NSApp.windows.contains {
      $0 !== alertWindow && $0.sheetParent == nil && $0.isVisible && $0.styleMask.contains(.titled)
    }
    if shouldRestoreAccessory(previousPolicy: previousPolicy,
                              hasVisibleNormalWindow: hasVisibleNormalWindow) {
      NSApp.setActivationPolicy(.accessory)
    }

    switch dialog {
    case .updateAvailable:
      switch response {
      case .alertFirstButtonReturn: return .update
      case .alertSecondButtonReturn: return .openReleasePage
      default: return .cancel
      }
    case .message:
      return .dismiss
    }
  }

  static func shouldRestoreAccessory(
    previousPolicy: NSApplication.ActivationPolicy,
    hasVisibleNormalWindow: Bool
  ) -> Bool {
    previousPolicy == .accessory && !hasVisibleNormalWindow
  }
}
