import Foundation

/// Parsed command line arguments for the mrprobe tool.
public struct ProbeArguments {
  public let command: String?
  public let interfaceName: String
  public let options: [String]

  /// Parses arguments after the executable name. `--interface` may appear anywhere.
  public static func parse(_ arguments: [String]) throws -> ProbeArguments {
    var remaining: [String] = []
    var interfaceName = "bridge0"
    var index = 0
    while index < arguments.count {
      let argument = arguments[index]
      if argument == "--interface" {
        guard index + 1 < arguments.count else {
          throw NSError(
            domain: "mrprobe", code: 2,
            userInfo: [NSLocalizedDescriptionKey: "--interface には NAME が必要です"])
        }
        interfaceName = try validatedInterfaceName(arguments[index + 1])
        index += 2
      } else if argument.hasPrefix("--interface=") {
        let value = String(argument.dropFirst("--interface=".count))
        interfaceName = try validatedInterfaceName(value)
        index += 1
      } else {
        remaining.append(arguments[index])
        index += 1
      }
    }
    return ProbeArguments(
      command: remaining.first, interfaceName: interfaceName, options: Array(remaining.dropFirst()))
  }

  private init(command: String?, interfaceName: String, options: [String]) {
    self.command = command
    self.interfaceName = interfaceName
    self.options = options
  }

  private static func validatedInterfaceName(_ name: String) throws -> String {
    guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      !name.hasPrefix("-")
    else {
      throw NSError(
        domain: "mrprobe", code: 2,
        userInfo: [NSLocalizedDescriptionKey: "--interface には有効な NAME が必要です"])
    }
    return name.lowercased() == NetworkInterfaceSelection.automaticName
      ? NetworkInterfaceSelection.automaticName : name
  }
}
