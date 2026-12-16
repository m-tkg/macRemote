import MacRemoteCore
import SwiftUI

@main struct MacRemoteApp: App {
  var body: some Scene {
    WindowGroup {
      VStack(spacing: 12) {
        Text("macRemote").font(.title)
        Text("通信の準備ができました").foregroundStyle(.secondary)
      }.padding(32).frame(minWidth: 320, minHeight: 180)
    }
  }
}
