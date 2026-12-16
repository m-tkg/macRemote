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
  try KeychainAccessAudit.checkAccess()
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

public protocol IdentityStoreProtocol: AnyObject {
  func save(_ data: Data, service: String) throws
  func load(service: String) throws -> Data?
  func delete(service: String) throws
}

public final class KeychainIdentityStore: IdentityStoreProtocol {
  public static let shared = KeychainIdentityStore()

  public func save(_ data: Data, service: String) throws {
    try keychain(data, service: service, operation: .save)
  }

  public func load(service: String) throws -> Data? {
    try keychain(nil, service: service, operation: .load)
  }

  public func delete(service: String) throws {
    try keychain(nil, service: service, operation: .delete)
  }
}

public final class MemoryIdentityStore: IdentityStoreProtocol {
  public static let shared = MemoryIdentityStore()

  private let lock = NSLock()
  private var values: [String: Data] = [:]

  public init() {}

  public func save(_ data: Data, service: String) throws {
    lock.lock()
    values[service] = data
    lock.unlock()
  }

  public func load(service: String) throws -> Data? {
    lock.lock()
    defer { lock.unlock() }
    return values[service]
  }

  public func delete(service: String) throws {
    lock.lock()
    values.removeValue(forKey: service)
    lock.unlock()
  }
}

public enum IdentityStoreProvider {
  private static let lock = NSLock()
  private static var testStore: IdentityStoreProtocol?

  public static var isTestHost: Bool {
    let environment = ProcessInfo.processInfo.environment
    return isTestHost(environment: environment)
  }

  static func isTestHost(environment: [String: String]) -> Bool {
    environment["XCTestConfigurationFilePath"] != nil
      || environment["XCTestBundlePath"] != nil
  }

  public static var current: IdentityStoreProtocol {
    lock.lock()
    defer { lock.unlock() }
    return testStore ?? (isTestHost ? MemoryIdentityStore.shared : KeychainIdentityStore.shared)
  }

  public static func installTestStore(_ store: IdentityStoreProtocol) {
    lock.lock()
    testStore = store
    lock.unlock()
    KeychainAccessAudit.forbidAccess()
  }
}

public enum KeychainAccessAudit {
  private static let lock = NSLock()
  private static var count = 0
  private static var forbidden = false

  public static var attemptedCalls: Int {
    lock.lock()
    defer { lock.unlock() }
    return count
  }

  public static func reset() {
    lock.lock()
    count = 0
    lock.unlock()
  }

  fileprivate static func forbidAccess() {
    lock.lock()
    forbidden = true
    lock.unlock()
  }

  fileprivate static func checkAccess() throws {
    lock.lock()
    let shouldReject = IdentityStoreProvider.isTestHost || forbidden
    guard shouldReject else {
      lock.unlock()
      return
    }
    count += 1
    lock.unlock()
    throw NSError(
      domain: "MacRemote.Keychain", code: 1,
      userInfo: [NSLocalizedDescriptionKey: "Keychain access attempted from a test host"])
  }
}
