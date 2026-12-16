import Darwin
import Foundation
import MacRemoteCore
import SwiftUI

@main
struct MacRemoteApp: App {
  @StateObject private var settings: AppSettings
  @StateObject private var model: RemoteSessionModel
  private var terminationObserver: NSObjectProtocol?
  private var signalSources: [DispatchSourceSignal] = []

  init() {
    let isTestHost = IdentityStoreProvider.isTestHost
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
    WindowGroup {
      MainWindow(settings: settings, model: model)
        .frame(minWidth: 780, minHeight: 540)
        .onDisappear { model.stop() }
        .onAppear {
          if !IdentityStoreProvider.isTestHost {
            model.start(settings: settings.snapshot)
          }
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
  }
}

private struct MainWindow: View {
  @ObservedObject var settings: AppSettings
  @ObservedObject var model: RemoteSessionModel
  @State private var isFullScreen = false
  @State private var hostWindow: NSWindow?

  var body: some View {
    VStack(spacing: 0) {
      if !isFullScreen {
        SettingsPanel(settings: settings, model: model)
        Divider()
      }
      Group {
        if model.settings.role == .main, model.connected || model.reconnecting {
          RemoteDisplay(model: model, isFullScreen: isFullScreen)
        } else if model.settings.role == .main {
          PeerList(model: model)
        } else {
          SecondaryStatus(model: model)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .onChange(of: settings.clipboardSharingEnabled) { _, enabled in
      model.setClipboardSharingEnabled(enabled)
    }
    .background(WindowReader(window: $hostWindow).frame(width: 0, height: 0))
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

  func makeNSView(context: Context) -> WindowReaderView {
    let view = WindowReaderView()
    let binding = $window
    view.onWindowChange = { newWindow in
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
          TextField("bridge0", text: $settings.interfaceName)
            .textFieldStyle(.roundedBorder)
            .frame(width: 130)
            .onSubmit { model.restart(settings: settings.snapshot) }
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
            Text("アクセシビリティ")
            Button(model.accessibilityPermissionGranted ? "許可済み" : "許可を確認") {
              model.requestAccessibilityPermission()
            }
            .disabled(model.accessibilityPermissionGranted)
          }
        }
        Spacer(minLength: 0)
      }
    }
    .padding(16)
    .background(.bar)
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
              Text(peer.name).font(.headline)
              Text(
                peer.versionMatches
                  ? "\(peer.address) • \(peer.interfaceName)"
                  : "\(peer.address) • バージョン不一致"
              )
              .font(.caption)
              .foregroundStyle(.secondary)
            }
            Spacer()
            Button("接続") {
              model.connect(to: peer)
            }
            .disabled(model.connecting || !peer.ready || !peer.versionMatches)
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
      if model.reconnecting {
        VStack(spacing: 10) {
          Text("再接続中…").font(.headline).foregroundStyle(.white)
          Button("やめる") { model.cancelReconnect() }
            .buttonStyle(.borderedProminent)
        }
        .padding(14)
        .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 9))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
