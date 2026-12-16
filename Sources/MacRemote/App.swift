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
        Button(model.overlayVisible ? "状態表示を隠す" : "状態表示を表示") {
          model.overlayVisible.toggle()
        }
        .keyboardShortcut("i", modifiers: [.command, .option])
      }
    }
  }
}

private struct MainWindow: View {
  @ObservedObject var settings: AppSettings
  @ObservedObject var model: RemoteSessionModel

  var body: some View {
    VStack(spacing: 0) {
      SettingsPanel(settings: settings, model: model)
      Divider()
      Group {
        if model.settings.role == .main, model.connected {
          RemoteDisplay(model: model)
        } else if model.settings.role == .main {
          PeerList(model: model)
        } else {
          SecondaryStatus(model: model)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
  }
}

private struct SettingsPanel: View {
  @ObservedObject var settings: AppSettings
  @ObservedObject var model: RemoteSessionModel

  var body: some View {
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

      if settings.role == .secondary {
        VStack(alignment: .leading, spacing: 8) {
          Text("画面収録")
          Button(model.screenPermissionGranted ? "許可済み" : "許可を確認") {
            model.requestScreenPermission()
          }
          .disabled(model.screenPermissionGranted)
        }
      }
      Spacer(minLength: 0)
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

  var body: some View {
    ZStack(alignment: .bottomTrailing) {
      RemoteDisplaySurface(presenter: model.surfacePresenter)
        .aspectRatio(model.aspectRatio, contentMode: .fit)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black)
      if model.settings.role == .main {
        VStack {
          HStack {
            Menu {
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
            Spacer()
          }
          Spacer()
        }
        .padding(10)
      }
      if model.overlayVisible {
        StatusOverlay(model: model)
          .padding(10)
      }
    }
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
