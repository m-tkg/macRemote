import SwiftUI

struct PairingApprovalView: View {
  let sas: String
  let decision: (Bool) -> Void

  var body: some View {
    VStack(spacing: 18) {
      Text("相手の画面に表示された番号と一致しますか？")
        .font(.headline)
      Text(sas)
        .font(.system(size: 42, weight: .bold, design: .monospaced))
        .accessibilityLabel(L10n.format("確認コード %@", sas))
      HStack(spacing: 12) {
        Button("一致しない") { decision(false) }
          .keyboardShortcut(.cancelAction)
        Button("一致する") { decision(true) }
          .keyboardShortcut(.defaultAction)
      }
    }
    .padding(28)
    .frame(minWidth: 390)
  }
}
