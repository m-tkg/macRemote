import Foundation

enum L10n {
  private static let peerNoticeKeys: Set<String> = [
    "キーとマウスの操作の許可が有効です", "キーとマウスの操作の許可が必要です",
    "仮想ディスプレイを作成できないためメイン画面に切り替えます",
    "選択した画面が見つからないためメイン画面に切り替えました",
    "画面収録の許可が必要です", "画面一覧の取得に失敗しました",
  ]

  static func string(_ key: String, locale: Locale = .current) -> String {
    let resource = LocalizedStringResource(
      String.LocalizationValue(key), table: "Localizable", locale: locale, bundle: .main)
    return String(localized: resource)
  }

  static func format(_ key: String, _ arguments: CVarArg...) -> String {
    String(format: string(key), locale: Locale.current, arguments: arguments)
  }

  static func format(_ key: String, arguments: [String], locale: Locale = .current) -> String {
    guard !arguments.isEmpty else { return string(key, locale: locale) }
    return String(format: string(key, locale: locale), locale: locale,
                  arguments: arguments.map { $0 as CVarArg })
  }

  static func peerNotice(_ key: String, arguments: [String], locale: Locale = .current) -> String {
    guard peerNoticeKeys.contains(key), arguments.isEmpty else {
      return string("接続相手から通知を受信しました", locale: locale)
    }
    return string(key, locale: locale)
  }
}
