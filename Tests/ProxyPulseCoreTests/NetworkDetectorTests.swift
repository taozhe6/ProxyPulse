import Foundation
import Testing
@testable import ProxyPulseCore

@Suite("Network detector")
struct NetworkDetectorTests {
    @Test("system command runner executes argument arrays without a shell")
    func systemRunner() async {
        let result = await SystemCommandRunner().run(CommandRequest(
            executableURL: URL(fileURLWithPath: "/bin/echo"),
            arguments: ["safe argument"],
            timeout: 1
        ))

        #expect(result.succeeded)
        #expect(result.standardOutput == "safe argument\n")
    }

    @Test("system command runner bounds execution time")
    func systemRunnerTimeout() async {
        let result = await SystemCommandRunner().run(CommandRequest(
            executableURL: URL(fileURLWithPath: "/bin/sleep"),
            arguments: ["1"],
            timeout: 0.05
        ))

        #expect(result.timedOut)
        #expect(!result.succeeded)
    }

    @Test("cancelling a command terminates its process promptly")
    func systemRunnerCancellation() async {
        let task = Task {
            await SystemCommandRunner().run(CommandRequest(
                executableURL: URL(fileURLWithPath: "/bin/sleep"),
                arguments: ["5"],
                timeout: 6
            ))
        }
        try? await Task.sleep(for: .milliseconds(50))
        let started = ContinuousClock.now
        task.cancel()
        _ = await task.value

        #expect(started.duration(to: .now) < .seconds(1))
    }

    @Test("system command runner drains concurrent output without starving readers")
    func concurrentSystemRunner() async {
        let runner = SystemCommandRunner()
        let results = await withTaskGroup(of: CommandResult.self, returning: [CommandResult].self) { group in
            for index in 0..<12 {
                group.addTask {
                    await runner.run(CommandRequest(
                        executableURL: URL(fileURLWithPath: "/usr/bin/printf"),
                        arguments: ["result-\(index)\\n"],
                        timeout: 1
                    ))
                }
            }
            var values: [CommandResult] = []
            for await result in group { values.append(result) }
            return values
        }

        #expect(results.count == 12)
        #expect(results.allSatisfy { $0.succeeded })
        #expect(Set(results.map(\.standardOutput)).count == 12)
    }

    @Test("capture uses the injected runner and returns a parsed snapshot")
    func injectedCapture() async {
        let folder = "shadowrocket-primary-tailscale-secondary"
        let runner = FixtureCommandRunner { request in
            switch request.arguments {
            case ["--nc", "list"]:
                return FixtureSupport.result(folder, "nc-list.txt")
            case ["--nc", "status", "SHADOW-UUID"]:
                return FixtureSupport.result(folder, "nc-status-shadowrocket.txt")
            case ["--nc", "status", "TAILSCALE-UUID"]:
                return FixtureSupport.result(folder, "nc-status-tailscale.txt")
            case ["--dns"]:
                return FixtureSupport.result(folder, "dns.txt")
            case ["--proxy"]:
                return FixtureSupport.result(folder, "proxy.txt")
            case ["--nwi"]:
                return FixtureSupport.result(folder, "nwi.txt")
            case ["-listallnetworkservices"]:
                return CommandResult(standardOutput: "An asterisk (*) denotes that a network service is disabled.\n")
            case let arguments where arguments.starts(with: ["-n", "get", "-inet6"]):
                return CommandResult(
                    standardError: FixtureSupport.text(folder, "route-ipv6-missing.txt"),
                    terminationStatus: 0
                )
            case let arguments where arguments.starts(with: ["-n", "get"]):
                return FixtureSupport.result(folder, "route-ipv4-default.txt")
            case let arguments where arguments.starts(with: ["getenv"]):
                return CommandResult()
            default:
                return CommandResult(terminationStatus: 64, launchError: "unexpected command")
            }
        }
        let detector = NetworkDetector(
            runner: runner,
            processEnvironment: [:],
            interfaceProvider: { [] }
        )

        let snapshot = await detector.capture()

        #expect(snapshot.primaryTunnel?.name == "Shadowrocket")
        #expect(snapshot.secondaryTunnels.isEmpty)
        #expect(snapshot.unverifiedTunnels.map(\.name) == ["Tailscale"])
        #expect(snapshot.ipv4.path == .tunneled(interface: "utun7"))
        #expect(snapshot.ipv6.path == .unavailable)
        #expect(snapshot.ipv6.evidenceSources == [
            "公网路由查询均无可用路由",
            "scutil --nwi（接口辅助）",
        ])
        #expect(snapshot.envResidue.state == .clean)
    }
}
