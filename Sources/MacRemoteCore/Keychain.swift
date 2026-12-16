import Foundation
import Security

private enum KeychainOperation {
  case save
  case load
  case delete
}

private func keychain(
  _ data: Data?, service: String, operation: KeychainOperation
) throws -> Data? {
  var query: [String: Any] = [
    kSecClass as String: kSecClassGenericPassword,
    kSecAttrService as String: service,
    kSecAttrAccount as String: "identity",
    kSecAttrSynchronizable as String: false,
  ]

  switch operation {
  case .save:
    SecItemDelete(query as CFDictionary)
    query[kSecValueData as String] = data
    query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    let status = SecItemAdd(query as CFDictionary, nil)
    guard status == errSecSuccess else {
      throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
    }
    return nil
  case .load:
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    if status == errSecItemNotFound {
      return nil
    }
    guard status == errSecSuccess, let value = result as? Data else {
      throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
    }
    return value
  case .delete:
    let status = SecItemDelete(query as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else {
      throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
    }
    return nil
  }
}

/// Stores local identity and peer data in the Keychain.
public enum IdentityStore {

  /// Saves a value under an injected Keychain service name.
  public static func save(_ data: Data, service: String) throws {
    try keychain(data, service: service, operation: .save)
  }

  /// Loads a value for the supplied Keychain service name.
  public static func load(service: String) throws -> Data? {
    try keychain(nil, service: service, operation: .load)
  }

  /// Deletes a value for the supplied Keychain service name.
  public static func delete(service: String) throws {
    try keychain(nil, service: service, operation: .delete)
  }
}
