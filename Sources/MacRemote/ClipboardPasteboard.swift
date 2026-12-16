import AppKit
import MacRemoteCore

final class SystemClipboardPasteboard: ClipboardPasteboard {
  private let pasteboard = NSPasteboard.general

  var changeCount: Int { pasteboard.changeCount }

  func readText() -> String? {
    pasteboard.string(forType: NSPasteboard.PasteboardType("public.utf8-plain-text"))
  }

  func containsType(_ type: String) -> Bool {
    pasteboard.types?.contains(NSPasteboard.PasteboardType(type)) == true
  }

  @discardableResult
  func writeText(_ text: String) -> Int {
    pasteboard.clearContents()
    pasteboard.setString(
      text, forType: NSPasteboard.PasteboardType("public.utf8-plain-text"))
    return pasteboard.changeCount
  }
}
