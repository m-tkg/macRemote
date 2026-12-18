import MacRemoteCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// A text field that sends what is typed and keeps itself empty.
///
/// Japanese and other input methods compose inside the field; the text is sent once committed.
/// Backspace on the empty field and Return are sent as keys.
final class RemoteTextField: UITextField, UITextFieldDelegate {
  var onText: (String) -> Void = { _ in }
  var onKey: (UInt16) -> Void = { _ in }

  override init(frame: CGRect) {
    super.init(frame: frame)
    delegate = self
    autocorrectionType = .no
    autocapitalizationType = .none
    spellCheckingType = .no
    smartQuotesType = .no
    smartDashesType = .no
    smartInsertDeleteType = .no
    returnKeyType = .default
    borderStyle = .roundedRect
    placeholder = "ここに入力"
    addTarget(self, action: #selector(editingChanged), for: .editingChanged)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

  @objc private func editingChanged() {
    guard markedTextRange == nil, let text, !text.isEmpty else { return }
    self.text = ""
    onText(text)
  }

  override func deleteBackward() {
    if text?.isEmpty ?? true { onKey(MacKeyCode.delete) } else { super.deleteBackward() }
  }

  func textFieldShouldReturn(_ textField: UITextField) -> Bool {
    if markedTextRange == nil { onKey(MacKeyCode.returnKey) }
    return false
  }
}

struct RemoteTextFieldView: UIViewRepresentable {
  let session: MobileSession

  func makeUIView(context: Context) -> RemoteTextField {
    let field = RemoteTextField()
    field.onText = { [weak session] text in session?.typeText(text) }
    field.onKey = { [weak session] code in session?.typeKey(code) }
    DispatchQueue.main.async { field.becomeFirstResponder() }
    return field
  }

  func updateUIView(_ uiView: RemoteTextField, context: Context) {}

  static func dismantleUIView(_ uiView: RemoteTextField, coordinator: ()) {
    uiView.resignFirstResponder()
  }
}

/// The system paste button: reading through it never asks for permission.
struct ClipboardSendButton: UIViewRepresentable {
  let session: MobileSession

  final class Target: UIView {
    var onText: (String) -> Void = { _ in }

    override init(frame: CGRect) {
      super.init(frame: frame)
      pasteConfiguration = UIPasteConfiguration(
        acceptableTypeIdentifiers: [UTType.plainText.identifier, UTType.text.identifier])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func canPaste(_ itemProviders: [NSItemProvider]) -> Bool { true }

    override func paste(itemProviders: [NSItemProvider]) {
      guard let provider = itemProviders.first(where: { $0.canLoadObject(ofClass: String.self) })
      else { return }
      _ = provider.loadObject(ofClass: String.self) { [weak self] text, _ in
        guard let text else { return }
        DispatchQueue.main.async { self?.onText(text) }
      }
    }
  }

  func makeUIView(context: Context) -> UIView {
    let container = UIView()
    let target = Target()
    target.onText = { [weak session] text in session?.sendClipboard(text) }
    container.addSubview(target)
    let configuration = UIPasteControl.Configuration()
    configuration.displayMode = .iconAndLabel
    configuration.cornerStyle = .medium
    let control = UIPasteControl(configuration: configuration)
    control.target = target
    control.translatesAutoresizingMaskIntoConstraints = false
    container.addSubview(control)
    NSLayoutConstraint.activate([
      control.leadingAnchor.constraint(equalTo: container.leadingAnchor),
      control.trailingAnchor.constraint(equalTo: container.trailingAnchor),
      control.topAnchor.constraint(equalTo: container.topAnchor),
      control.bottomAnchor.constraint(equalTo: container.bottomAnchor),
    ])
    return container
  }

  func updateUIView(_ uiView: UIView, context: Context) {}
}

/// Keys the software keyboard lacks, shown above it with the text field.
struct KeyBar: View {
  @ObservedObject var session: MobileSession

  private struct ModifierKey: Identifiable {
    let code: UInt16
    let label: String
    var id: UInt16 { code }
  }

  private struct SpecialKey: Identifiable {
    let code: UInt16
    let label: String
    var id: UInt16 { code }
  }

  private let modifiers = [
    ModifierKey(code: MacKeyCode.command, label: "⌘"),
    ModifierKey(code: MacKeyCode.option, label: "⌥"),
    ModifierKey(code: MacKeyCode.control, label: "⌃"),
    ModifierKey(code: MacKeyCode.shift, label: "⇧"),
  ]

  private let keys = [
    SpecialKey(code: MacKeyCode.escape, label: "esc"),
    SpecialKey(code: MacKeyCode.tab, label: "tab"),
    SpecialKey(code: MacKeyCode.leftArrow, label: "←"),
    SpecialKey(code: MacKeyCode.upArrow, label: "↑"),
    SpecialKey(code: MacKeyCode.downArrow, label: "↓"),
    SpecialKey(code: MacKeyCode.rightArrow, label: "→"),
    SpecialKey(code: MacKeyCode.eisu, label: "英数"),
    SpecialKey(code: MacKeyCode.kana, label: "かな"),
    SpecialKey(code: MacKeyCode.forwardDelete, label: "⌦"),
  ]

  var body: some View {
    VStack(spacing: 6) {
      ScrollView(.horizontal, showsIndicators: false) {
        GlassEffectContainer(spacing: 6) {
        HStack(spacing: 6) {
          ForEach(modifiers) { key in
            let latched = session.latchedModifiers.contains(key.code)
            Button(key.label) { session.toggleModifier(key.code) }
              .buttonStyle(KeyButtonStyle(highlighted: latched))
          }
          Divider().frame(height: 24)
          ForEach(keys) { key in
            Button(key.label) { session.typeKey(key.code) }
              .buttonStyle(KeyButtonStyle(highlighted: false))
          }
        }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
      }
      HStack(spacing: 8) {
        RemoteTextFieldView(session: session)
          .frame(height: 34)
        if session.clipboardEnabled {
          // Sends the iPhone or iPad clipboard to the Mac's clipboard.
          ClipboardSendButton(session: session)
            .frame(width: 110, height: 34)
        }
      }
      .padding(.horizontal, 8)
    }
    .padding(.vertical, 6)
    .background(.bar)
  }
}

private struct KeyButtonStyle: ButtonStyle {
  let highlighted: Bool

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(.system(size: 15, weight: .medium))
      .frame(minWidth: 36, minHeight: 32)
      .padding(.horizontal, 4)
      .foregroundStyle(.primary)
      .glassEffect(
        highlighted || configuration.isPressed
          ? .regular.tint(.accentColor.opacity(0.5)).interactive() : .regular.interactive(),
        in: .rect(cornerRadius: 8))
  }
}
