import Darwin
import AppKit
import Combine
import Foundation
import MacRemoteCore
import ServiceManagement
import SwiftUI

private let showMainWindowNotification = Notification.Name("com.mtkg.macRemote.showMainWindow")

private enum InstanceLockState: Equatable {
  case acquired
  case heldByOther
  case unavailable
}

private enum ExistingInstanceRequestResult {
  case acquired
  case existingInstance
  case unavailable
  case busyWithoutVisibleProcess
}

private final class MacRemoteInstanceLock {
  static let shared = MacRemoteInstanceLock()
  private let descriptor: Int32
  private(set) var isOwner: Bool
  private(set) var state: InstanceLockState

  private init() {
    let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("com.mtkg.macRemote", isDirectory: true)
    do {
      try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    } catch {
      descriptor = -1
      isOwner = false
      state = .unavailable
      NSLog("macRemote: could not create instance lock directory: %@", error.localizedDescription)
      return
    }
    descriptor = open(support.appendingPathComponent("instance.lock").path,
                      O_CREAT | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
    guard descriptor >= 0 else {
      isOwner = false
      state = .unavailable
      NSLog("macRemote: could not open instance lock: errno=%d", errno)
      return
    }
    if flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
      isOwner = true
      state = .acquired
    } else {
      isOwner = false
      state = Self.isLockHeldError(errno) ? .heldByOther : .unavailable
      if state == .unavailable {
        NSLog("macRemote: could not acquire instance lock: errno=%d", errno)
      }
    }
  }

  func tryAcquire() -> Bool {
    guard descriptor >= 0 else { return false }
    guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
      let error = errno
      state = Self.isLockHeldError(error) ? .heldByOther : .unavailable
      if state == .unavailable {
        NSLog("macRemote: could not acquire instance lock: errno=%d", error)
      }
      return false
    }
    isOwner = true
    state = .acquired
    return true
  }

  private static func isLockHeldError(_ error: Int32) -> Bool {
    error == EWOULDBLOCK || error == EAGAIN
  }

  deinit {
    if isOwner { flock(descriptor, LOCK_UN) }
    if descriptor >= 0 { close(descriptor) }
  }
}

private func requestExistingInstanceToShowWindow(bundleIdentifier: String)
  -> ExistingInstanceRequestResult
{
  for _ in 0..<25 {
    if MacRemoteInstanceLock.shared.tryAcquire() { return .acquired }
    if MacRemoteInstanceLock.shared.state == .unavailable { return .unavailable }
    if let existing = NSRunningApplication.runningApplications(
      withBundleIdentifier: bundleIdentifier
    ).first(where: {
      $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && !$0.isTerminated
    }) {
      if existing.isFinishedLaunching {
        DistributedNotificationCenter.default().postNotificationName(
          showMainWindowNotification, object: nil, userInfo: nil, deliverImmediately: true)
        existing.activate(options: [.activateAllWindows])
        return .existingInstance
      }
    }
    usleep(50_000)
  }
  if MacRemoteInstanceLock.shared.tryAcquire() { return .acquired }
  if MacRemoteInstanceLock.shared.state == .unavailable { return .unavailable }
  if let existing = NSRunningApplication.runningApplications(
    withBundleIdentifier: bundleIdentifier
  ).first(where: {
    $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && !$0.isTerminated
  }), existing.isFinishedLaunching {
    DistributedNotificationCenter.default().postNotificationName(
      showMainWindowNotification, object: nil, userInfo: nil, deliverImmediately: true)
    existing.activate(options: [.activateAllWindows])
    return .existingInstance
  }
  return .busyWithoutVisibleProcess
}

@main
struct MacRemoteApp: App {
  @NSApplicationDelegateAdaptor(MacRemoteAppDelegate.self) private var appDelegate
  @Environment(\.openWindow) private var openWindow
  @StateObject private var settings: AppSettings
  @StateObject private var model: RemoteSessionModel
  @State private var updateCoordinator: UpdateCoordinator
  private var settingsCancellables: Set<AnyCancellable>
  @State private var didStart = false
  private var terminationObserver: NSObjectProtocol?
  private var signalSources: [DispatchSourceSignal] = []

  init() {
    let isTestHost = IdentityStoreProvider.isTestHost
    if !isTestHost, !MacRemoteInstanceLock.shared.isOwner,
      MacRemoteInstanceLock.shared.state != .unavailable
    {
      let result = requestExistingInstanceToShowWindow(
        bundleIdentifier: Bundle.main.bundleIdentifier ?? "com.mtkg.macRemote")
      switch result {
      case .acquired, .unavailable:
        break
      case .existingInstance:
        Darwin.exit(0)
      case .busyWithoutVisibleProcess:
        NSLog("macRemote: instance lock is busy but no running application was found")
        Darwin.exit(1)
      }
    }
    let defaults =
      isTestHost
      ? UserDefaults(suiteName: "com.mtkg.macRemote.tests.\(UUID().uuidString)") ?? .standard
      : .standard
    let settings = AppSettings(defaults: defaults)
    _settings = StateObject(wrappedValue: settings)
    let model = RemoteSessionModel()
    _model = StateObject(wrappedValue: model)
    _updateCoordinator = State(initialValue: UpdateCoordinator(
      isSessionActive: { model.sessionRole != nil || model.connected || model.connecting },
      endSession: { model.disconnect() }))
    settingsCancellables = settings.bind(to: model, refreshInterfaceOptions: !isTestHost)
    terminationObserver = NotificationCenter.default.addObserver(
      forName: NSApplication.willTerminateNotification, object: nil, queue: nil
    ) { _ in model.stop() }
    if isTestHost {
      signalSources = []
    } else {
      signalSources = [SIGTERM, SIGINT].map { signalNumber in
        signal(signalNumber, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
        source.setEventHandler {
          model.stop()
          Darwin.exit(128 + signalNumber)
        }
        source.resume()
        return source
      }
    }
  }

  var body: some Scene {
    Window("macRemote", id: "main") {
      MainWindow(settings: settings, model: model, appDelegate: appDelegate)
        .frame(minWidth: 780, minHeight: 540)
        .onAppear {
          appDelegate.installMainWindowOpener { openWindow(id: "main") }
          startModelIfNeeded()
        }
        .sheet(isPresented: model.approvalPresented) {
          if let sas = model.approvalSAS {
            PairingApprovalView(sas: sas) { approved in
              model.resolveApproval(approved)
            }
          }
        }
        .alert(
          L10n.format("%@ はほかの機器と接続中です", model.pendingTakeover?.name ?? ""),
          isPresented: Binding(
            get: { model.pendingTakeover != nil },
            set: { if !$0 { model.resolveTakeover(false) } })
        ) {
          Button("切断して接続", role: .destructive) { model.resolveTakeover(true) }
          Button("キャンセル", role: .cancel) { model.resolveTakeover(false) }
        } message: {
          Text("いまの接続を切断して、この Mac から接続します。ペアリング済みの機器だけが切断できます")
        }
    }
    Window("設定", id: "settings") {
      SettingsPanel(settings: settings, model: model)
        .frame(minWidth: 780)
    }
    .windowResizability(.contentSize)
    .commands {
      CommandGroup(after: .appInfo) {
        Button(updateCoordinator.menuTitle) { updateCoordinator.checkForUpdates() }
          .disabled(updateCoordinator.isUpdating || updateCoordinator.isPresentingDialog)
      }
      CommandGroup(replacing: .appSettings) {
        Button("設定を開く") {
          appDelegate.showSettingsWindow { openWindow(id: "settings") }
        }
          .keyboardShortcut(",", modifiers: [.control, .command])
      }
      CommandGroup(after: .sidebar) {
        Button("フルスクリーン切替") { model.toggleFullScreen() }
          .keyboardShortcut("f", modifiers: [.control, .command])
          .disabled(model.sessionRole == .secondary)
        Button(L10n.string(model.overlayVisible ? "状態表示を隠す" : "状態表示を表示")) {
          settings.showStatisticsOverlay.toggle()
        }
        .keyboardShortcut("i", modifiers: [.control, .command])
      }
    }
    MenuBarExtra {
      MenuBarContents(model: model, appDelegate: appDelegate, updateCoordinator: updateCoordinator)
    } label: {
      Image("MenuBarIcon").renderingMode(.template)
        .onAppear {
          appDelegate.installMainWindowOpener { openWindow(id: "main") }
          startModelIfNeeded()
        }
    }
    .menuBarExtraStyle(.menu)
  }

  private func startModelIfNeeded() {
    model.overlayVisible = settings.showStatisticsOverlay
    model.onApprovalRequested = { appDelegate.showMainWindow() }
    weak let session = model
    let updater = updateCoordinator
    appDelegate.isSessionActive = {
      // The updater ends the session itself and must be able to quit without asking.
      guard let session, !updater.isUpdating else { return false }
      return session.sessionRole != nil || session.connected || session.connecting
    }
    guard !IdentityStoreProvider.isTestHost, !didStart else { return }
    didStart = true
    updateCoordinator.start()
    NSApp.setActivationPolicy(.regular)
    model.start(settings: settings.snapshot)
  }
}

private struct MenuBarContents: View {
  @ObservedObject var model: RemoteSessionModel
  let appDelegate: MacRemoteAppDelegate
  let updateCoordinator: UpdateCoordinator
  @Environment(\.openWindow) private var openWindow

  var body: some View {
    Text("MacRemote").font(.headline)
    Divider()
    Text(model.connected ? L10n.format("接続中: %@", model.remoteName) : model.status)
      .lineLimit(1)
      .onAppear { installWindowOpener() }
    Divider()
    Button("ウィンドウを開く") { appDelegate.showMainWindow() }
    Button("設定を開く") { appDelegate.showSettingsWindow { openWindow(id: "settings") } }
    Button(updateCoordinator.menuTitle) { updateCoordinator.checkForUpdates() }
      .disabled(updateCoordinator.isUpdating || updateCoordinator.isPresentingDialog)
    if model.peers.isEmpty {
      Text("接続先を検索中")
    } else {
      Menu("接続先") {
        ForEach(model.peers) { peer in
          Button(L10n.format(
            peer.canConnect || !peer.canTakeOver ? "%@ — 接続" : "%@ — 切断して接続…", peer.name)
          ) {
            appDelegate.showMainWindow()
            model.requestConnection(to: peer)
          }
            .disabled(
              model.connected || model.connecting || model.isExploring
                || !(peer.canConnect || peer.canTakeOver))
        }
      }
      .disabled(model.connected || model.connecting || model.isExploring || model.sessionRole != nil)
    }
    if model.connected || model.connecting {
      Button("切断") { model.disconnect() }
        .disabled(!model.connected && !model.connecting)
    }
    Divider()
    Button("終了") { NSApp.terminate(nil) }
      .keyboardShortcut("q")
  }

  // The menu remains available even when the main Window scene has not appeared yet.
  func installWindowOpener() {
    appDelegate.installMainWindowOpener { openWindow(id: "main") }
  }
}

/// Sits in front of SwiftUI's window delegate to ask before a window closes a live session.
/// Every other delegate message goes to the original delegate unchanged.
final class SessionWindowCloseGuard: NSObject, NSWindowDelegate {
  private weak var original: NSWindowDelegate?
  private let shouldConfirm: () -> Bool
  private let disconnect: () -> Void
  private var isAsking = false

  init(
    original: NSWindowDelegate?, shouldConfirm: @escaping () -> Bool,
    disconnect: @escaping () -> Void
  ) {
    self.original = original
    self.shouldConfirm = shouldConfirm
    self.disconnect = disconnect
  }

  override func responds(to selector: Selector!) -> Bool {
    super.responds(to: selector) || original?.responds(to: selector) == true
  }

  override func forwardingTarget(for selector: Selector!) -> Any? {
    original?.responds(to: selector) == true ? original : nil
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    if original?.windowShouldClose?(sender) == false { return false }
    guard shouldConfirm() else { return true }
    guard !isAsking else { return false }
    isAsking = true
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = L10n.string("接続を切断して閉じますか？")
    alert.informativeText = L10n.string("ウィンドウを閉じると、Secondary との接続を切断します。")
    alert.addButton(withTitle: L10n.string("切断して閉じる"))
    alert.addButton(withTitle: L10n.string("キャンセル"))
    alert.beginSheetModal(for: sender) { [weak self, weak sender] response in
      guard let self else { return }
      self.isAsking = false
      guard response == .alertFirstButtonReturn, let sender else { return }
      self.disconnect()
      // `close` skips `windowShouldClose`, so the dialog does not appear again.
      sender.close()
    }
    return false
  }
}

final class MacRemoteAppDelegate: NSObject, NSApplicationDelegate {
  weak var mainWindow: NSWindow?
  /// Set by the main window: whether closing it would end a session, and how to end it.
  var sessionCloseHandlers: (shouldConfirm: () -> Bool, disconnect: () -> Void)? {
    didSet { if let mainWindow { installCloseGuard(on: mainWindow) } }
  }
  private var closeGuards: [ObjectIdentifier: SessionWindowCloseGuard] = [:]
  var openMainWindow: (() -> Void)?
  private var pendingOpenRequest = false
  private var activateWhenWindowAppears = false

  func applicationDidFinishLaunching(_ notification: Notification) {
    NSApp.setActivationPolicy(.regular)
    NotificationCenter.default.addObserver(
      self, selector: #selector(windowClosed), name: NSWindow.willCloseNotification, object: nil)
    DistributedNotificationCenter.default().addObserver(
      self, selector: #selector(receivedShowMainWindowRequest),
      name: showMainWindowNotification, object: nil)
  }

  deinit {
    DistributedNotificationCenter.default().removeObserver(
      self, name: showMainWindowNotification, object: nil)
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

  /// Set at launch: whether quitting now would end a session in either role.
  var isSessionActive: (() -> Bool)?
  private var isAskingToQuit = false

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    // Logging out, restarting and shutting down are not interrupted.
    guard isSessionActive?() == true, !Self.isSystemQuit() else { return .terminateNow }
    guard !isAskingToQuit else { return .terminateCancel }
    isAskingToQuit = true
    DispatchQueue.main.async {
      NSApp.activate()
      let alert = NSAlert()
      alert.alertStyle = .warning
      alert.messageText = L10n.string("接続中のまま終了しますか？")
      alert.informativeText = L10n.string("終了すると、ほかの機器との接続が切れます。")
      alert.addButton(withTitle: L10n.string("終了"))
      alert.addButton(withTitle: L10n.string("キャンセル"))
      let quit = alert.runModal() == .alertFirstButtonReturn
      self.isAskingToQuit = false
      NSApp.reply(toApplicationShouldTerminate: quit)
    }
    return .terminateLater
  }

  /// A quit Apple Event carries a reason only when the system sends it for logout or shutdown.
  private static func isSystemQuit() -> Bool {
    let quitReasonKeyword: AEKeyword = 0x7768_793F  // 'why?'
    return NSAppleEventManager.shared().currentAppleEvent?
      .attributeDescriptor(forKeyword: quitReasonKeyword) != nil
  }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
    showMainWindow()
    return true
  }

  func installMainWindowOpener(_ opener: @escaping () -> Void) {
    openMainWindow = opener
    if pendingOpenRequest {
      pendingOpenRequest = false
      showMainWindow()
    }
  }

  func setMainWindow(_ window: NSWindow?) {
    mainWindow = window
    if let window { installCloseGuard(on: window) }
    guard let window, activateWhenWindowAppears else { return }
    activateWhenWindowAppears = false
    activate(window)
  }

  func showMainWindow() {
    NSApp.setActivationPolicy(.regular)
    if let window = mainWindow {
      activate(window)
      return
    }
    activateWhenWindowAppears = true
    guard let openMainWindow else {
      pendingOpenRequest = true
      return
    }
    openMainWindow()
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      if let window = self.mainWindow { self.activate(window) }
      else { NSApp.activate() }
    }
  }

  /// Wraps the window's delegate once; called again if SwiftUI replaces the delegate.
  private func installCloseGuard(on window: NSWindow) {
    guard let handlers = sessionCloseHandlers, !(window.delegate is SessionWindowCloseGuard)
    else { return }
    let closeGuard = SessionWindowCloseGuard(
      original: window.delegate, shouldConfirm: handlers.shouldConfirm,
      disconnect: handlers.disconnect)
    // The window holds its delegate weakly.
    closeGuards[ObjectIdentifier(window)] = closeGuard
    window.delegate = closeGuard
  }

  private func activate(_ window: NSWindow) {
    if window.isMiniaturized { window.deminiaturize(nil) }
    window.makeKeyAndOrderFront(nil)
    NSApp.activate()
  }

  @objc private func receivedShowMainWindowRequest(_ notification: Notification) {
    showMainWindow()
  }

  func showSettingsWindow(_ open: () -> Void) {
    NSApp.setActivationPolicy(.regular)
    open()
    DispatchQueue.main.async { NSApp.activate() }
  }

  @objc private func windowClosed(_ notification: Notification) {
    guard let closingWindow = notification.object as? NSWindow,
      closingWindow.sheetParent == nil
    else { return }
    if closingWindow === mainWindow { mainWindow = nil }
    closeGuards.removeValue(forKey: ObjectIdentifier(closingWindow))
    DispatchQueue.main.async {
      guard !self.activateWhenWindowAppears, self.mainWindow == nil else { return }
      let hasVisibleWindow = NSApp.windows.contains {
        $0 !== closingWindow && $0.sheetParent == nil && $0.isVisible
          && $0.styleMask.contains(.titled)
      }
      if !hasVisibleWindow { NSApp.setActivationPolicy(.accessory) }
    }
  }
}

private struct MainWindow: View {
  @ObservedObject var settings: AppSettings
  @ObservedObject var model: RemoteSessionModel
  let appDelegate: MacRemoteAppDelegate
  @State private var isFullScreen = false
  @State private var hostWindow: NSWindow?
  @Environment(\.openWindow) private var openWindow

  var body: some View {
    VStack(spacing: 0) {
      Group {
        if model.sessionRole == .main, model.connected {
          RemoteDisplay(
            model: model, shortcuts: settings.keyShortcuts,
            alwaysShowControls: settings.alwaysShowControlsInFullScreen, isFullScreen: isFullScreen)
        } else if model.sessionRole == .secondary {
          SecondaryStatus(model: model)
        } else {
          PeerList(model: model) {
            appDelegate.showSettingsWindow { openWindow(id: "settings") }
          }
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .onAppear {
      // Exploration can pick an interface while the Settings window is closed.
      model.onInterfaceSelection = { name in settings.interfaceName = name }
      // The delegate outlives this view; keep only a weak reference to the session.
      weak let session = model
      appDelegate.sessionCloseHandlers = (
        shouldConfirm: {
          guard let session else { return false }
          return session.sessionRole == .main && (session.connected || session.connecting)
        },
        disconnect: { session?.disconnect() }
      )
      if let hostWindow {
        appDelegate.setMainWindow(hostWindow)
        isFullScreen = hostWindow.styleMask.contains(.fullScreen)
      }
    }
    .background(
      WindowReader(window: $hostWindow) { appDelegate.setMainWindow($0) }
        .frame(width: 0, height: 0))
    .onChange(of: hostWindow) { _, window in
      appDelegate.setMainWindow(window)
    }
    .onReceive(
      NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)
    ) { notification in
      guard let source = notification.object as? NSWindow,
        source === hostWindow
      else { return }
      isFullScreen = true
    }
    .onReceive(
      NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)
    ) { notification in
      guard let source = notification.object as? NSWindow,
        source === hostWindow
      else { return }
      isFullScreen = false
      model.releaseAllInput()
    }
  }
}

private struct WindowReader: NSViewRepresentable {
  @Binding var window: NSWindow?
  let onWindowChange: (NSWindow?) -> Void

  func makeNSView(context: Context) -> WindowReaderView {
    let view = WindowReaderView()
    let binding = $window
    view.onWindowChange = { newWindow in
      onWindowChange(newWindow)
      DispatchQueue.main.async {
        guard binding.wrappedValue !== newWindow else { return }
        binding.wrappedValue = newWindow
      }
    }
    return view
  }

  func updateNSView(_ nsView: WindowReaderView, context: Context) {
    let binding = $window
    nsView.onWindowChange = { newWindow in
      onWindowChange(newWindow)
      DispatchQueue.main.async {
        guard binding.wrappedValue !== newWindow else { return }
        binding.wrappedValue = newWindow
      }
    }
  }
}

private final class WindowReaderView: NSView {
  var onWindowChange: ((NSWindow?) -> Void)?

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    onWindowChange?(window)
  }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Reflects `SMAppService.mainApp`, which the user can also change in System Settings.
@MainActor
private final class LoginItemController: ObservableObject {
  @Published private(set) var status = SMAppService.mainApp.status
  @Published private(set) var errorMessage: String?
  private var observer: NSObjectProtocol?

  init() {
    observer = NotificationCenter.default.addObserver(
      forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.refresh() }
    }
  }

  deinit {
    if let observer { NotificationCenter.default.removeObserver(observer) }
  }

  var enabled: Bool { status == .enabled || status == .requiresApproval }
  var requiresApproval: Bool { status == .requiresApproval }

  func setEnabled(_ enabled: Bool) {
    errorMessage = nil
    do {
      if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
    } catch {
      errorMessage = L10n.format("ログイン時の起動を変更できませんでした: %@", error.localizedDescription)
    }
    refresh()
  }

  func refresh() { status = SMAppService.mainApp.status }
}

private struct SettingsPanel: View {
  @ObservedObject var settings: AppSettings
  @ObservedObject var model: RemoteSessionModel
  @StateObject private var loginItem = LoginItemController()

  var body: some View {
    Form {
      Section("基本設定") {
        VStack(alignment: .leading, spacing: 6) {
          Toggle("ログイン時に起動", isOn: Binding(
            get: { loginItem.enabled },
            set: { loginItem.setEnabled($0) }))
          if loginItem.requiresApproval {
            HStack {
              Text("システム設定で MacRemote のログイン時の起動を許可してください")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
              Spacer()
              Button("システム設定を開く") { SMAppService.openSystemSettingsLoginItems() }
            }
          }
          if let message = loginItem.errorMessage {
            Text(message).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
          }
        }
        LabeledContent("インターフェース") {
          HStack {
            Picker("インターフェース", selection: Binding(
              get: { settings.interfaceName },
              set: { value in
                guard settings.interfaceName != value else { return }
                settings.interfaceName = value
                model.restart(settings: settings.snapshot)
              })) {
              Text("自動（ケーブル）").tag(NetworkInterfaceSelection.automaticName)
              ForEach(model.interfaceOptions) { option in Text(option.title).tag(option.name) }
            }
            .labelsHidden()
            .disabled(model.connected || model.connecting || model.isExploring)
          Button(model.isExploring
              ? L10n.format("探索中…（残り %lld 秒）／中止", Int64(model.explorationSecondsRemaining ?? 0))
              : L10n.string("探索")) {
              if model.isExploring { model.cancelExploration() } else { model.startExploration() }
            }
            .fixedSize()
            .disabled(!model.isExploring && (model.connected || model.connecting))
          }
        }
        if let message = model.explorationMessage {
          Text(message).font(.caption).foregroundStyle(.secondary)
        }
      }
      Section {
        Group {
          Picker("圧縮", selection: $settings.compression) {
            Text("自動").tag(TileCompression.automatic)
            Text("none").tag(TileCompression.none)
            Text("lz4").tag(TileCompression.lz4)
            Text("hevc").tag(TileCompression.hevc)
          }
          if settings.compression == .hevc || settings.compression == .automatic {
            Picker("HEVC Mbps", selection: $settings.hevcBitrateMbps) {
              Text("自動（50 Mbps）").tag(0)
              Text("20 Mbps").tag(20)
              Text("50 Mbps").tag(50)
              Text("100 Mbps").tag(100)
            }
          }
          Stepper(L10n.format("ACK上限: %lld", Int64(settings.maximumInFlight)), value: $settings.maximumInFlight, in: 1...3)
        }
      } header: {
        Text("映像")
      } footer: {
        Text("この Mac からほかの Mac に接続したときに使います。接続された側は、接続してきた Mac の設定に従います")
          .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      }
      Section {
        ForEach(settings.keyShortcuts) { shortcut in
          HStack {
            Text(shortcut.title).font(.body.monospaced())
            Spacer()
            Button(role: .destructive) {
              settings.keyShortcuts.removeAll { $0.id == shortcut.id }
            } label: {
              Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help(L10n.string("削除"))
          }
        }
        KeyShortcutEditor(settings: settings)
        VStack(alignment: .leading, spacing: 6) {
          Toggle("フルスクリーンでも左上のボタンを常に表示", isOn: $settings.alwaysShowControlsInFullScreen)
          Text("オフのときは、ポインタを左上の角に持っていくと「表示画面」とショートカットのボタンが出ます")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
      } header: {
        Text("送信するショートカット")
      } footer: {
        Text("登録したキーの組み合わせは、接続中の画面の左上に「表示画面」と並んでボタンで表示されます。押すと相手の Mac に送ります。この Mac が先に使ってしまうショートカット（⌃Space など）も送れます")
          .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      }
      Section("共有と許可") {
        Toggle("クリップボードを共有", isOn: $settings.clipboardSharingEnabled)
        Toggle("音声を転送", isOn: $settings.audioSharingEnabled)
      }
      Section {
        Group {
          VStack(alignment: .leading, spacing: 6) {
            Toggle("iPhone・iPad から Wi-Fi で接続できるようにする", isOn: $settings.mobileAccessEnabled)
              .disabled(model.connected || model.connecting)
            Text("同じネットワークの iPhone・iPad に、この Mac を接続先として表示します")
              .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
          }
          HStack {
            Text("画面収録")
            Spacer()
            Button(L10n.string(model.screenPermissionGranted ? "許可済み" : "許可を確認")) {
              model.requestScreenPermission()
            }
            .disabled(model.screenPermissionGranted)
          }
          VStack(alignment: .leading, spacing: 6) {
            HStack {
              Text("キーとマウスの操作の許可")
              Spacer()
              Button(L10n.string(model.inputPostingPermissionGranted ? "許可済み" : "許可を確認")) {
                model.requestInputPostingPermission()
              }
              .disabled(model.inputPostingPermissionGranted)
            }
            Text("許可の確認が出ない場合は、システム設定 → プライバシーとセキュリティ → アクセシビリティの設定を確認してください")
              .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text("許可したのに反映されない場合は、MacRemote を終了して起動し直してください")
              .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
          }
        }
      } header: {
        Text("ほかの機器から操作されるとき")
      }
    }
    .formStyle(.grouped)
    .fixedSize(horizontal: false, vertical: true)
    .scrollDisabled(true)
    .padding(.horizontal, 8)
    .padding(.vertical, 4)
    .background(.bar)
    .onAppear {
      model.onInterfaceSelection = { name in settings.interfaceName = name }
      model.refreshInterfaceOptions(savedName: settings.interfaceName)
    }
  }
}

/// Builds a key combination from modifier toggles and a key, or by pressing it.
private struct KeyShortcutEditor: View {
  @ObservedObject var settings: AppSettings
  @StateObject private var recorder = KeyShortcutRecorder()
  @State private var modifiers: UInt64 = 0
  @State private var keyCode: UInt16 = MacKeyCode.space

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 6) {
        ForEach(KeyShortcut.modifierKeys, id: \.flag) { modifier in
          Toggle(modifier.symbol, isOn: Binding(
            get: { modifiers & modifier.flag != 0 },
            set: { on in modifiers = on ? modifiers | modifier.flag : modifiers & ~modifier.flag }))
            .toggleStyle(.button)
        }
        Picker("キー", selection: $keyCode) {
          ForEach(KeyShortcut.keys, id: \.code) { key in Text(key.label).tag(key.code) }
        }
        .labelsHidden()
        .frame(width: 110)
        Text(candidate.title).font(.body.monospaced()).foregroundStyle(.secondary)
        Spacer()
        Button(recorder.isRecording ? L10n.string("キーを押してください…") : L10n.string("キーを押して入力")) {
          if recorder.isRecording { recorder.stop() } else { recorder.start() }
        }
        Button("追加") {
          if settings.addKeyShortcut(candidate) { modifiers = 0 }
        }
        .disabled(!canAdd)
      }
      if settings.keyShortcuts.count >= AppSettings.maximumKeyShortcuts {
        Text(L10n.format("登録できるのは %lld 個までです", Int64(AppSettings.maximumKeyShortcuts)))
          .font(.caption).foregroundStyle(.secondary)
      } else if isDuplicate {
        Text("同じ組み合わせが登録済みです").font(.caption).foregroundStyle(.secondary)
      }
    }
    .onAppear {
      recorder.onRecord = { code, flags in
        keyCode = code
        modifiers = flags
      }
    }
    .onDisappear { recorder.stop() }
  }

  private var candidate: KeyShortcut { KeyShortcut(keyCode: keyCode, modifiers: modifiers) }

  private var isDuplicate: Bool {
    settings.keyShortcuts.contains { $0.keyCode == keyCode && $0.modifiers == modifiers & KeyShortcut.modifierMask }
  }

  private var canAdd: Bool {
    !isDuplicate && settings.keyShortcuts.count < AppSettings.maximumKeyShortcuts
  }
}

/// Captures the next key press in this app. Combinations macOS keeps for itself never arrive;
/// those are set with the toggles instead.
private final class KeyShortcutRecorder: ObservableObject {
  @Published private(set) var isRecording = false
  var onRecord: ((UInt16, UInt64) -> Void)?
  private var monitor: Any?

  func start() {
    guard monitor == nil else { return }
    isRecording = true
    monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      guard let self else { return event }
      let code = UInt16(event.keyCode)
      guard KeyShortcut.isRegistrable(keyCode: code) else { return nil }
      let flags = (event.cgEvent?.flags.rawValue ?? 0) & KeyShortcut.modifierMask
      self.onRecord?(code, flags)
      self.stop()
      return nil
    }
  }

  func stop() {
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
    isRecording = false
  }

  deinit { stop() }
}

private struct PeerList: View {
  @ObservedObject var model: RemoteSessionModel
  let openSettings: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        Text("接続先").font(.title3.bold())
        Spacer()
        Button(action: openSettings) {
          Label("設定を開く", systemImage: "gearshape")
        }
      }
      Text(model.status).font(.caption).foregroundStyle(.secondary)
      if let message = model.explorationMessage {
        Text(message).font(.caption).foregroundStyle(.secondary)
      }
      if !model.acceptStatus.isEmpty {
        Label(L10n.format("ほかの機器からの接続: %@", model.acceptStatus), systemImage: "arrow.down.left")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      if model.peers.isEmpty {
        ContentUnavailableView(
          "接続先を検索中",
          systemImage: "display.2",
          description: Text("接続したい Mac で MacRemote を起動してください。"))
      } else {
        List(model.peers) { peer in
          HStack {
            VStack(alignment: .leading, spacing: 4) {
              Text("\(peer.name) — \(peer.interfaceName) \(model.interfaceKindTitle(for: peer.interfaceName) ?? "")")
                .font(.headline)
              Text(
                !peer.versionMatches ? L10n.format("%@ • バージョン不一致", peer.address)
                  : peer.busy ? L10n.format("%@ • ほかの機器と接続中", peer.address)
                  : !peer.ready ? L10n.format("%@ • 相手の Mac で画面収録の許可が必要です", peer.address)
                  : peer.address
              )
              .font(.caption)
              .foregroundStyle(.secondary)
            }
            Spacer()
            Button(L10n.string(peer.canConnect || !peer.canTakeOver ? "接続" : "切断して接続…")) {
              model.requestConnection(to: peer)
            }
            .disabled(
              model.connecting || model.isExploring || !(peer.canConnect || peer.canTakeOver))
          }
          .padding(.vertical, 4)
        }
      }
    }
    .padding(20)
  }
}

private struct SecondaryStatus: View {
  @ObservedObject var model: RemoteSessionModel

  var body: some View {
    VStack(spacing: 14) {
      Image(systemName: "display")
        .font(.system(size: 48))
        .foregroundStyle(.secondary)
      Text(model.connected
        ? L10n.format("%@ から操作されています", model.remoteName)
        : L10n.string("ほかの機器が接続しようとしています"))
        .font(.title2.bold())
      Text(model.status).foregroundStyle(.secondary)
      if model.connected {
        Button("切断") { model.disconnect() }
      }
      if model.connected && model.overlayVisible {
        StatusOverlay(model: model)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}

private struct RemoteDisplay: View {
  @ObservedObject var model: RemoteSessionModel
  let shortcuts: [KeyShortcut]
  let alwaysShowControls: Bool
  let isFullScreen: Bool
  @State private var isAtTopLeftCorner = false
  @State private var isMenuTracking = false
  /// Keeps the controls up in full screen while the pointer moves along them.
  @State private var isHoveringControls = false

  var body: some View {
    ZStack(alignment: .bottomTrailing) {
      RemoteDisplaySurface(
        presenter: model.surfacePresenter, stream: model.receivedStream,
        onInput: model.sendInputEvent
      )
      .aspectRatio(model.aspectRatio, contentMode: .fit)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(.black)
      if isFullScreen {
        CornerHoverTracker(isHovering: $isAtTopLeftCorner)
          .frame(width: 140, height: 56)
          .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      }
      // The controls stay in the view tree and only fade in and out. Adding and removing buttons
      // while the menu bar is open makes SwiftUI rebuild the open main menu, which AppKit
      // rejects with an exception (seen in full screen when the pointer reached the menu bar).
      HStack(spacing: 8) {
        displayMenu
        shortcutButtons
      }
      .padding(10)
      .contentShape(Rectangle())
      .onHover { isHoveringControls = $0 }
      .opacity(controlsVisible ? 1 : 0)
      .allowsHitTesting(controlsVisible)
      .accessibilityHidden(!controlsVisible)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
          if model.overlayVisible {
        StatusOverlay(model: model)
          .padding(10)
      }
      if let notice = model.importantNotice {
        VStack {
          HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
            Text(notice)
            Button("閉じる") { model.dismissImportantNotice() }
              .buttonStyle(.borderless)
          }
          .font(.callout)
          .foregroundStyle(.white)
          .padding(10)
          .background(.orange.opacity(0.9), in: RoundedRectangle(cornerRadius: 8))
          Spacer()
        }
        .padding(10)
      }
    }
    .onChange(of: isFullScreen) { _, isFullScreen in
      if isFullScreen {
        isAtTopLeftCorner = false
        isMenuTracking = false
        isHoveringControls = false
      }
    }
    .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) {
      _ in isMenuTracking = true
    }
    .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) {
      _ in isMenuTracking = false
    }
  }

  private var controlsVisible: Bool {
    !isFullScreen || alwaysShowControls || isAtTopLeftCorner || isMenuTracking
      || isHoveringControls
  }

  private var displayMenu: some View {
    Menu {
      Button("フルスクリーン切替") { model.toggleFullScreen() }
      Divider()
      Button("切断") { model.disconnect() }
      Divider()
      ForEach(model.availableDisplays) { display in
        let selection = DisplaySelection.physical(displayID: display.id)
        Button {
          model.selectDisplay(selection)
        } label: {
          let title =
            "\(display.name) (\(display.pixelWidth)×\(display.pixelHeight))\(display.isMain ? " · Main" : "")"
          if model.selectedDisplay == selection {
            Label(title, systemImage: "checkmark")
          } else {
            Text(title)
          }
        }
      }
      Divider()
      Button {
        model.selectDisplay(.virtual)
      } label: {
        if model.selectedDisplay == .virtual {
          Label("仮想ディスプレイ", systemImage: "checkmark")
        } else {
          Text("仮想ディスプレイ")
        }
      }
    } label: {
      Label("表示画面", systemImage: "display")
    }
    .fixedSize()
    .focusable(false)
    .disabled(!model.connected || model.availableDisplays.isEmpty)
  }

  /// One button per registered key combination; each sends it to the remote Mac.
  private var shortcutButtons: some View {
    ForEach(shortcuts) { shortcut in
      Button(shortcut.title) { model.sendKeyShortcut(shortcut) }
        .fixedSize()
        .help(L10n.format("%@ を相手の Mac に送る", shortcut.title))
        .focusable(false)
        .disabled(!model.connected)
    }
  }
}

private struct StatusOverlay: View {
  @ObservedObject var model: RemoteSessionModel

  var body: some View {
    VStack(alignment: .trailing, spacing: 3) {
      Text(model.status)
      Text(model.remoteName.isEmpty ? L10n.string("相手を待っています") : model.remoteName)
      Text(String(format: "%.1f fps", model.framesPerSecond))
      Text(L10n.format("表示→ACK送信 中央値 %@ / p95 %@", model.latencyMedianText, model.latencyP95Text))
      if model.sessionRole == .main {
        if let stream = model.receivedStream {
          Text(stream.compression == .hevc
            ? L10n.format("映像 HEVC（%lld Mbps）", Int64(model.settings.hevcBitrateMbps == 0 ? 50 : model.settings.hevcBitrateMbps))
            : L10n.format("映像 %@", stream.compression == .lz4 ? "LZ4" : L10n.string("none")))
        }
        Text(L10n.format("キー→表示 中央値 %@ / p95 %@", model.inputLatencyMedianText, model.inputLatencyP95Text))
        Text(L10n.format("受信 %.2f Mbps", model.receiveMegabitsPerSecond))
        Text(L10n.format("復号 中央値 %@ / p95 %@", model.decodeMedianText, model.decodeP95Text))
        Text(L10n.format("表示 中央値 %@ / p95 %@", model.displayMedianText, model.displayP95Text))
        Text(L10n.format("送信側 %.1f fps", model.senderFPS))
        Text(L10n.format("送信 ACK 中央値 %@ / p95 %@", model.senderLatencyMedianText, model.senderLatencyP95Text))
      }
    }
    .font(.system(size: 11, design: .rounded))
    .foregroundStyle(.white)
    .padding(8)
    .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 7))
  }
}
