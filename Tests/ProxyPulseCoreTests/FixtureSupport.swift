import Foundation
@testable import ProxyPulseCore

enum FixtureSupport {
    static func text(_ folder: String? = nil, _ name: String) -> String {
        var url = Bundle.module.resourceURL!.appendingPathComponent("Fixtures", isDirectory: true)
        if let folder { url.appendPathComponent(folder, isDirectory: true) }
        url.appendPathComponent(name)
        return try! String(contentsOf: url, encoding: .utf8)
    }

    static func result(_ folder: String? = nil, _ name: String, status: Int32 = 0) -> CommandResult {
        CommandResult(standardOutput: text(folder, name), terminationStatus: status)
    }

    static let emptyProxy = CommandResult(standardOutput: "<dictionary> {\n  FTPPassive : 1\n}\n")
    static let emptyNWI = CommandResult(standardOutput: "Network information\n")
}

struct FixtureCommandRunner: CommandRunning {
    let handler: @Sendable (CommandRequest) -> CommandResult

    func run(_ command: CommandRequest) async -> CommandResult {
        handler(command)
    }
}
