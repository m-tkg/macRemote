import MacRemoteCore
import SwiftUI

@main
struct MacRemoteMobileApp: App {
  @StateObject private var session = MobileSession()
  @Environment(\.scenePhase) private var scenePhase

  var body: some Scene {
    WindowGroup {
      ContentView(session: session)
        .onAppear { session.startBrowsing() }
    }
    .onChange(of: scenePhase) { _, phase in
      switch phase {
      case .active: session.enterForeground()
      case .background: session.enterBackground()
      default: break
      }
    }
    .commands {
      // One window is enough, and Command-N belongs to the Mac.
      CommandGroup(replacing: .newItem) {}
      SessionCommands(session: session)
    }
  }
}

/// The iPadOS menu bar. Shortcuts use Control-Command, which is never sent to the Mac.
private struct SessionCommands: Commands {
  @ObservedObject var session: MobileSession

  var body: some Commands {
    CommandMenu("接続") {
      Picker("画面", selection: Binding(
        get: { session.selectedDisplay ?? .virtual },
        set: { session.selectDisplay($0) })
      ) {
        Text("この端末に合わせた画面").tag(DisplaySelection.virtual)
        ForEach(session.displays) { display in
          Text(display.name.isEmpty ? "画面 \(display.id)" : display.name)
            .tag(DisplaySelection.physical(displayID: display.id))
        }
      }
      .disabled(!session.isConnected)
      Divider()
      Toggle("キーボードバーを表示", isOn: $session.keyboardVisible)
        .keyboardShortcut("k", modifiers: [.control, .command])
        .disabled(!session.isConnected)
      Button("拡大を元に戻す") { session.screenView?.resetZoom() }
        .keyboardShortcut("0", modifiers: [.control, .command])
        .disabled(!session.isConnected)
      Divider()
      Toggle("音声を再生", isOn: $session.audioEnabled)
      Toggle("クリップボードを共有", isOn: $session.clipboardEnabled)
      Divider()
      Button("切断") { session.disconnect() }
        .keyboardShortcut("d", modifiers: [.control, .command])
        .disabled(session.phase == .idle)
    }
  }
}

struct RemoteScreen: UIViewRepresentable {
  @ObservedObject var session: MobileSession

  func makeUIView(context: Context) -> RemoteScreenView {
    let view = RemoteScreenView()
    view.onInput = { [weak session] event in session?.send(event) }
    view.latchedFlags = { [weak session] in session?.latchedFlags ?? 0 }
    view.onActionFinished = { [weak session] in session?.releaseLatchedModifiers() }
    view.onWindowSizeChange = { [weak session] size in session?.windowSizeChanged(size) }
    session.frameSink.attach(view.displayLayer)
    session.screenView = view
    return view
  }

  func updateUIView(_ view: RemoteScreenView, context: Context) {
    view.stream = session.stream
    view.inputEnabled = !session.transitioning
  }

  static func dismantleUIView(_ view: RemoteScreenView, coordinator: ()) {
    view.releaseKeys()
  }
}

struct ContentView: View {
  @ObservedObject var session: MobileSession

  var body: some View {
    Group {
      switch session.phase {
      case .idle:
        PeerListView(session: session)
      case .connecting(let name):
        ConnectingView(session: session, name: name)
      case .connected:
        ConnectedView(session: session)
      }
    }
    .alert(
      "ペアリングの確認",
      isPresented: Binding(
        get: { session.approvalSAS != nil },
        set: { if !$0, session.approvalSAS != nil { session.resolveApproval(false) } })
    ) {
      Button("一致する") { session.resolveApproval(true) }
      Button("キャンセル", role: .cancel) { session.resolveApproval(false) }
    } message: {
      Text("接続先の Mac に表示されたコードと同じか確認してください。\n\n\(session.approvalSAS ?? "")")
    }
    .alert(
      "\(session.pendingTakeover?.name ?? "") はほかの機器と接続中です",
      isPresented: Binding(
        get: { session.pendingTakeover != nil },
        set: { if !$0 { session.resolveTakeover(false) } })
    ) {
      Button("切断して接続", role: .destructive) { session.resolveTakeover(true) }
      Button("キャンセル", role: .cancel) { session.resolveTakeover(false) }
    } message: {
      Text("いまの接続を切断して、この端末から接続します。ペアリング済みの端末だけが切断できます")
    }
  }
}

private struct PeerListView: View {
  @ObservedObject var session: MobileSession

  var body: some View {
    NavigationStack {
      List {
        if let status = session.status {
          Section { Text(status).foregroundStyle(.secondary) }
        }
        Section {
          if session.peers.isEmpty {
            HStack(spacing: 12) {
              ProgressView()
              Text("Mac を探しています")
                .foregroundStyle(.secondary)
            }
          }
          ForEach(session.peers) { peer in
            Button {
              session.requestConnection(to: peer)
            } label: {
              HStack {
                Image(systemName: "desktopcomputer")
                VStack(alignment: .leading) {
                  Text(peer.name).foregroundStyle(.primary)
                  if !peer.record.versionMatches {
                    Text("macRemote のバージョンが合いません").font(.caption)
                      .foregroundStyle(.secondary)
                  } else if peer.record.busy {
                    Text("ほかの機器と接続中です。タップすると切断して接続できます").font(.caption)
                      .foregroundStyle(.secondary)
                  } else if !peer.record.ready {
                    Text("この Mac で画面収録の許可が必要です").font(.caption)
                      .foregroundStyle(.secondary)
                  }
                }
              }
            }
            .disabled(!peer.canConnect && !peer.canTakeOver)
          }
        } header: {
          Text("接続先")
        } footer: {
          Text("操作したい Mac で macRemote を開き、設定の「iPhone・iPad から Wi-Fi で接続できるようにする」をオンにしてください。")
        }
        Section {
          Toggle("音声を再生", isOn: $session.audioEnabled)
          Toggle("クリップボードを共有", isOn: $session.clipboardEnabled)
          Picker("画質", selection: $session.bitRateMbps) {
            Text("自動").tag(0)
            Text("20 Mbps").tag(20)
            Text("50 Mbps").tag(50)
            Text("100 Mbps").tag(100)
          }
        } header: {
          Text("設定")
        } footer: {
          Text("Mac でコピーした文字はこの端末のクリップボードに入ります。この端末から Mac へは、キーボードバーのペーストボタンで送ります。")
        }
        Section("操作") {
          Label("1本指でなぞる: カーソルを動かす", systemImage: "hand.point.up")
          Label("タップ: クリック", systemImage: "hand.tap")
          Label("2本指でタップ: 右クリック", systemImage: "hand.tap")
          Label("2本指でなぞる: スクロール", systemImage: "arrow.up.and.down")
          Label("タップしてすぐなぞる: ドラッグ", systemImage: "hand.draw")
          Label("ピンチ: 拡大・縮小", systemImage: "arrow.up.left.and.arrow.down.right")
        }
        .font(.callout)
      }
      .navigationTitle("macRemote")
    }
  }
}

private struct ConnectingView: View {
  @ObservedObject var session: MobileSession
  let name: String

  var body: some View {
    VStack(spacing: 16) {
      ProgressView()
      Text("\(name) に接続中")
      Button("キャンセル") { session.disconnect() }
    }
  }
}

private struct ConnectedView: View {
  @ObservedObject var session: MobileSession
  @State private var showsStatus = false

  var body: some View {
    VStack(spacing: 0) {
      RemoteScreen(session: session)
        .ignoresSafeArea(edges: session.keyboardVisible ? [.top, .horizontal] : .all)
        .overlay {
          if session.transitioning {
            ProgressView()
              .padding(14)
              .glassEffect(.regular, in: .circle)
          }
        }
        .overlay(alignment: .topTrailing) { controls }
        .overlay(alignment: .top) {
          if showsStatus, let status = session.status {
            Text(status)
              .font(.footnote)
              .padding(.horizontal, 14).padding(.vertical, 8)
              .glassEffect(.regular, in: .capsule)
              .padding(.top, 8)
              .transition(.opacity)
          }
        }
      if session.keyboardVisible {
        KeyBar(session: session)
      }
    }
    .background(Color.black.ignoresSafeArea())
    .statusBarHidden()
    .persistentSystemOverlays(.hidden)
    .onChange(of: session.status) { _, status in
      guard status != nil else { return }
      withAnimation { showsStatus = true }
      DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
        withAnimation { showsStatus = false }
      }
    }
  }

  private var controls: some View {
    GlassEffectContainer(spacing: 8) {
      HStack(spacing: 8) {
        Button {
          session.keyboardVisible.toggle()
        } label: {
          Image(systemName: session.keyboardVisible ? "keyboard.chevron.compact.down" : "keyboard")
            .frame(width: 36, height: 36)
        }
        .glassEffect(.regular.interactive(), in: .circle)
        Menu {
          Picker("画面", selection: Binding(
            get: { session.selectedDisplay ?? .virtual },
            set: { session.selectDisplay($0) })
          ) {
            Text("この端末に合わせた画面").tag(DisplaySelection.virtual)
            ForEach(session.displays) { display in
              Text(display.name.isEmpty ? "画面 \(display.id)" : display.name)
                .tag(DisplaySelection.physical(displayID: display.id))
            }
          }
          Toggle("音声を再生", isOn: $session.audioEnabled)
          Toggle("クリップボードを共有", isOn: $session.clipboardEnabled)
          Button("拡大を元に戻す") { session.screenView?.resetZoom() }
          Button("切断", role: .destructive) { session.disconnect() }
        } label: {
          Image(systemName: "ellipsis")
            .frame(width: 36, height: 36)
        }
        .glassEffect(.regular.interactive(), in: .circle)
      }
    }
    .font(.title3)
    .foregroundStyle(.primary)
    .padding(10)
  }
}
