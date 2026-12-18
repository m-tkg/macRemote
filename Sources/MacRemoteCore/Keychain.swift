import Foundation
import Synchronization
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
    _ = try keychain(data, service: service, operation: .save)
  }

  public func load(service: String) throws -> Data? {
    try keychain(nil, service: service, operation: .load)
  }

  public func delete(service: String) throws {
    _ = try keychain(nil, service: service, operation: .delete)
  }
}

public final class MemoryIdentityStore: IdentityStoreProtocol {
  public static let shared = MemoryIdentityStore()

  private let values = Mutex<[String: Data]>([:])

  public init() {}

  public func save(_ data: Data, service: String) throws {
    values.withLock { $0[service] = data }
  }

  public func load(service: String) throws -> Data? {
    values.withLock { $0[service] }
  }

  public func delete(service: String) throws {
    _ = values.withLock { $0.removeValue(forKey: service) }
  }
}

public enum IdentityStoreProvider {
  private static let testStore = Mutex<IdentityStoreProtocol?>(nil)

  public static var isTestHost: Bool {
    let environment = ProcessInfo.processInfo.environment
    return isTestHost(environment: environment)
  }

  static func isTestHost(environment: [String: String]) -> Bool {
    environment["XCTestConfigurationFilePath"] != nil
      || environment["XCTestBundlePath"] != nil
  }

  public static var current: IdentityStoreProtocol {
    let installed: IdentityStoreProtocol? = testStore.withLock { $0 }
    return installed ?? (isTestHost ? MemoryIdentityStore.shared : KeychainIdentityStore.shared)
  }

  public static func installTestStore(_ store: IdentityStoreProtocol) {
    testStore.withLock { $0 = store }
    KeychainAccessAudit.forbidAccess()
  }
}

public enum KeychainAccessAudit {
  private struct State {
    var count = 0
    var forbidden = false
  }

  private static let state = Mutex(State())

  public static var attemptedCalls: Int {
    state.withLock { $0.count }
  }

  public static func reset() {
    state.withLock { $0.count = 0 }
  }

  fileprivate static func forbidAccess() {
    state.withLock { $0.forbidden = true }
  }

  fileprivate static func checkAccess() throws {
    let isTestHost = IdentityStoreProvider.isTestHost
    let rejected = state.withLock { state in
      guard isTestHost || state.forbidden else { return false }
      state.count += 1
      return true
    }
    guard rejected else { return }
    throw NSError(
      domain: "MacRemote.Keychain", code: 1,
      userInfo: [NSLocalizedDescriptionKey: "Keychain access attempted from a test host"])
  }
}
