import Darwin
import AppKit
import Combine
import Foundation
import MacRemoteCore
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
    _settings = StateObject(wrappedValue: AppSettings(defaults: defaults))
    let model = RemoteSessionModel()
    _model = StateObject(wrappedValue: model)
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
        .onChange(of: settings.role) { _, _ in
          model.restart(settings: settings.snapshot)
        }
        .onChange(of: settings.compression) { _, _ in
          model.restart(settings: settings.snapshot)
        }
        .onChange(of: settings.maximumInFlight) { _, _ in
          model.restart(settings: settings.snapshot)
        }
        .sheet(isPresented: model.approvalPresented) {
          if let sas = model.approvalSAS {
            PairingApprovalView(sas: sas) { approved in
              model.resolveApproval(approved)
            }
          }
        }
    }
    .commands {
      CommandGroup(replacing: .newItem) {}
    }
    .commands {
      CommandMenu("表示") {
        Button("フルスクリーン切替") { model.toggleFullScreen() }
          .keyboardShortcut("f", modifiers: [.control, .command])
          .disabled(model.settings.role != .main)
        Button(model.overlayVisible ? "状態表示を隠す" : "状態表示を表示") {
          model.overlayVisible.toggle()
        }
        .keyboardShortcut("i", modifiers: [.control, .command])
      }
    }
    MenuBarExtra {
      MenuBarContents(model: model, appDelegate: appDelegate)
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
    model.onApprovalRequested = { appDelegate.showMainWindow() }
    guard !IdentityStoreProvider.isTestHost, !didStart else { return }
    didStart = true
    NSApp.setActivationPolicy(.regular)
    model.start(settings: settings.snapshot)
  }
}

private struct MenuBarContents: View {
  @ObservedObject var model: RemoteSessionModel
  let appDelegate: MacRemoteAppDelegate
  @Environment(\.openWindow) private var openWindow

  var body: some View {
    Text(model.connected ? "接続中: \(model.remoteName)" : model.status)
      .lineLimit(1)
      .onAppear { installWindowOpener() }
    Divider()
    Button("ウィンドウを開く") { appDelegate.showMainWindow() }
    if model.settings.role == .main {
      if model.peers.isEmpty {
        Text("接続先を検索中")
      } else {
        Menu("接続先") {
          ForEach(model.peers) { peer in
            Button("\(peer.name) — 接続") {
              appDelegate.showMainWindow()
              model.connect(to: peer)
            }
              .disabled(model.connected || model.connecting || model.isExploring
                || !peer.ready || !peer.versionMatches)
          }
        }
        .disabled(model.connected || model.connecting || model.isExploring)
      }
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

private final class MacRemoteAppDelegate: NSObject, NSApplicationDelegate {
  weak var mainWindow: NSWindow?
  var openMainWindow: (() -> Void)?
  private var pendingOpenRequest = false
  private var activateWhenWindowAppears = false

  func applicationDidFinishLaunching(_ notification: Notification) {
    NSApp.setActivationPolicy(.regular)
    NotificationCenter.default.addObserver(
      self, selector: #selector(windowBecameKey), name: NSWindow.didBecomeKeyNotification,
      object: nil)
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

  private func activate(_ window: NSWindow) {
    if window.isMiniaturized { window.deminiaturize(nil) }
    window.makeKeyAndOrderFront(nil)
    NSApp.activate()
  }

  @objc private func receivedShowMainWindowRequest(_ notification: Notification) {
    showMainWindow()
  }

  @objc private func windowBecameKey(_ notification: Notification) {
    guard let window = notification.object as? NSWindow,
      window.sheetParent == nil, window.styleMask.contains(.titled)
    else { return }
    NSApp.setActivationPolicy(.regular)
    setMainWindow(window)
  }

  @objc private func windowClosed(_ notification: Notification) {
    guard let closingWindow = notification.object as? NSWindow,
      closingWindow.sheetParent == nil
    else { return }
    if closingWindow === mainWindow { mainWindow = nil }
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

  var body: some View {
    VStack(spacing: 0) {
      if !isFullScreen {
        SettingsPanel(settings: settings, model: model)
        Divider()
      }
      Group {
        if model.settings.role == .main, model.connected {
          RemoteDisplay(model: model, isFullScreen: isFullScreen)
        } else if model.settings.role == .main {
          PeerList(model: model)
        } else {
          SecondaryStatus(model: model)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .onAppear {
      if let hostWindow {
        appDelegate.setMainWindow(hostWindow)
        isFullScreen = hostWindow.styleMask.contains(.fullScreen)
      }
    }
    .onChange(of: settings.clipboardSharingEnabled) { _, enabled in
      model.setClipboardSharingEnabled(enabled)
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

private struct SettingsPanel: View {
  @ObservedObject var settings: AppSettings
  @ObservedObject var model: RemoteSessionModel

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(alignment: .center, spacing: 18) {
        VStack(alignment: .leading, spacing: 8) {
          Text("macRemote").font(.title2.bold())
          Picker("役割", selection: $settings.role) {
            ForEach(DeviceRole.allCases) { role in
              Text(role.title).tag(role)
            }
          }
          .pickerStyle(.segmented)
          .frame(width: 230)
        }

        VStack(alignment: .leading, spacing: 8) {
          Text("インターフェース")
          HStack(spacing: 8) {
            Picker("インターフェース", selection: Binding(
              get: { settings.interfaceName },
              set: { value in
                guard settings.interfaceName != value else { return }
                settings.interfaceName = value
                model.restart(settings: settings.snapshot)
              })) {
              Text("自動（ケーブル）")
                .tag(NetworkInterfaceSelection.automaticName)
              ForEach(model.interfaceOptions) { option in
                Text(option.title).tag(option.name)
              }
            }
            .labelsHidden()
            .frame(width: 290)
            .disabled(model.connected || model.connecting || model.isExploring)

            Button(model.isExploring
              ? "探索中…（残り \(model.explorationSecondsRemaining ?? 0) 秒）／中止"
              : "探索") {
              if model.isExploring { model.cancelExploration() }
              else { model.startExploration() }
            }
            .disabled(!model.isExploring && (model.connected || model.connecting))
          }
          if let message = model.explorationMessage {
            Text(message).font(.caption).foregroundStyle(.secondary)
          }
        }

        VStack(alignment: .leading, spacing: 8) {
          Text("圧縮")
          Picker("圧縮", selection: $settings.compression) {
            Text("none").tag(TileCompression.none)
            Text("lz4").tag(TileCompression.lz4)
          }
          .labelsHidden()
          .frame(width: 100)
        }

        VStack(alignment: .leading, spacing: 8) {
          Text("ACK上限")
          Stepper("\(settings.maximumInFlight)", value: $settings.maximumInFlight, in: 1...3)
            .frame(width: 110)
        }
        Spacer(minLength: 0)
      }

      HStack(spacing: 18) {
        Toggle("クリップボードを共有", isOn: $settings.clipboardSharingEnabled)
          .toggleStyle(.checkbox)

        if settings.role == .secondary {
          VStack(alignment: .leading, spacing: 4) {
            Text("画面収録")
            Button(model.screenPermissionGranted ? "許可済み" : "許可を確認") {
              model.requestScreenPermission()
            }
            .disabled(model.screenPermissionGranted)
          }
          VStack(alignment: .leading, spacing: 4) {
            Text("キーとマウスの操作の許可")
            Button(model.inputPostingPermissionGranted ? "許可済み" : "許可を確認") {
              model.requestInputPostingPermission()
            }
            .disabled(model.inputPostingPermissionGranted)
            Text("許可の確認が出ない場合は、システム設定 → プライバシーとセキュリティ → アクセシビリティの設定を確認してください")
              .font(.caption)
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
              .frame(maxWidth: 220, alignment: .leading)
            Text("許可したのに反映されない場合は、MacRemote を終了して起動し直してください")
              .font(.caption)
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
              .frame(maxWidth: 220, alignment: .leading)
          }
        }
        Spacer(minLength: 0)
      }
    }
    .padding(16)
    .background(.bar)
    .onAppear {
      model.onInterfaceSelection = { name in settings.interfaceName = name }
      model.refreshInterfaceOptions(savedName: settings.interfaceName)
    }
    .onReceive(Timer.publish(every: 3, on: .main, in: .common).autoconnect()) { _ in
      model.refreshInterfaceOptions()
    }
  }
}

private struct PeerList: View {
  @ObservedObject var model: RemoteSessionModel

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        Text("接続先").font(.title3.bold())
        Spacer()
        Text(model.status).foregroundStyle(.secondary)
      }
      if model.peers.isEmpty {
        ContentUnavailableView(
          "Secondaryを検索中",
          systemImage: "display.2",
          description: Text("同じネットワーク上でSecondaryを起動してください。"))
      } else {
        List(model.peers) { peer in
          HStack {
            VStack(alignment: .leading, spacing: 4) {
              Text("\(peer.name) — \(peer.interfaceName) \(model.interfaceKindTitle(for: peer.interfaceName) ?? "")")
                .font(.headline)
              Text(
                peer.versionMatches ? peer.address : "\(peer.address) • バージョン不一致"
              )
              .font(.caption)
              .foregroundStyle(.secondary)
            }
            Spacer()
            Button("接続") {
              model.connect(to: peer)
            }
            .disabled(model.connecting || model.isExploring || !peer.ready || !peer.versionMatches)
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
      Text(model.connected ? "接続中: \(model.remoteName)" : "Secondary待機中")
        .font(.title2.bold())
      Text(model.status).foregroundStyle(.secondary)
      if model.connected {
        StatusOverlay(model: model)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}

private struct RemoteDisplay: View {
  @ObservedObject var model: RemoteSessionModel
  let isFullScreen: Bool
  @State private var isAtTopLeftCorner = false
  @State private var isMenuTracking = false

  var body: some View {
    ZStack(alignment: .bottomTrailing) {
      RemoteDisplaySurface(
        presenter: model.surfacePresenter, stream: model.receivedStream,
        onInput: model.sendInputEvent
      )
      .aspectRatio(model.aspectRatio, contentMode: .fit)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(.black)
      if isFullScreen && model.settings.role == .main {
        CornerHoverTracker(isHovering: $isAtTopLeftCorner)
          .frame(width: 140, height: 56)
          .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      }
      if model.settings.role == .main
        && (!isFullScreen || isAtTopLeftCorner || isMenuTracking)
      {
        displayMenu
          .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      }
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
      }
    }
    .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) {
      _ in isMenuTracking = true
    }
    .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) {
      _ in isMenuTracking = false
    }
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
    .disabled(!model.connected || model.availableDisplays.isEmpty)
    .padding(10)
  }
}

private struct StatusOverlay: View {
  @ObservedObject var model: RemoteSessionModel

  var body: some View {
    VStack(alignment: .trailing, spacing: 3) {
      Text(model.status)
      Text(model.remoteName.isEmpty ? "相手を待っています" : model.remoteName)
      Text(String(format: "%.1f fps", model.framesPerSecond))
      Text("表示→ACK送信 中央値 \(model.latencyMedianText) / p95 \(model.latencyP95Text)")
      if model.settings.role == .main {
        Text("キー→表示 中央値 \(model.inputLatencyMedianText) / p95 \(model.inputLatencyP95Text)")
        Text(String(format: "受信 %.2f Mbps", model.receiveMegabitsPerSecond))
        Text("復号 中央値 \(model.decodeMedianText) / p95 \(model.decodeP95Text)")
        Text("表示 中央値 \(model.displayMedianText) / p95 \(model.displayP95Text)")
        Text(String(format: "送信側 %.1f fps", model.senderFPS))
        Text("送信 ACK 中央値 \(model.senderLatencyMedianText) / p95 \(model.senderLatencyP95Text)")
      }
    }
    .font(.system(size: 11, design: .rounded))
    .foregroundStyle(.white)
    .padding(8)
    .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 7))
  }
}
