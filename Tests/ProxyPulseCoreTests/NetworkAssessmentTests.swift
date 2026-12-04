import Foundation
import Testing
@testable import ProxyPulseCore

@Suite("Network assessment")
struct NetworkAssessmentTests {
    @Test("idle utun interfaces do not override effective physical routes")
    func multipleUtunDirectNetwork() {
        let folder = "multiple-utun-direct"
        let evidence = NetworkRawEvidence(
            networkServices: FixtureSupport.result(folder, "nc-list.txt"),
            ipv4Routes: [
                "default": FixtureSupport.result(folder, "route-ipv4.txt"),
                "1.1.1.1": FixtureSupport.result(folder, "route-ipv4.txt"),
            ],
            ipv6Routes: ["default": FixtureSupport.result(folder, "route-ipv6.txt")],
            dns: FixtureSupport.result(folder, "dns.txt"),
            systemProxy: FixtureSupport.emptyProxy,
            networkInformation: FixtureSupport.result(folder, "nwi.txt"),
            interfaces: [
                NetworkInterface(name: "en0", isUp: true, isRunning: true, isPointToPoint: false, isLoopback: false, addresses: ["192.168.1.25", "2001:db8::25"]),
                NetworkInterface(name: "utun3", isUp: true, isRunning: true, isPointToPoint: true, isLoopback: false, addresses: ["10.0.0.1"]),
                NetworkInterface(name: "utun4", isUp: true, isRunning: true, isPointToPoint: true, isLoopback: false, addresses: ["10.0.0.2"]),
            ]
        )

        let snapshot = NetworkSnapshotParser.parse(evidence)
        let assessment = NetworkAssessment.evaluate(snapshot)

        #expect(snapshot.primaryTunnel == nil)
        #expect(snapshot.secondaryTunnels.isEmpty)
        #expect(snapshot.ipv4.path == .physical(interface: "en0"))
        #expect(snapshot.ipv6.path == .physical(interface: "en0"))
        #expect(assessment.captureMode == .direct)
    }

    @Test("IPv6 physical path raises attention alongside tunneled IPv4")
    func ipv6PhysicalBypass() {
        let folder = "ipv6-physical-bypass"
        let evidence = NetworkRawEvidence(
            networkServices: FixtureSupport.result(folder, "nc-list.txt"),
            tunnelStatuses: ["SHADOW-UUID": FixtureSupport.result(folder, "nc-status.txt")],
            ipv4Routes: ["default": FixtureSupport.result(folder, "route-ipv4.txt")],
            ipv6Routes: ["default": FixtureSupport.result(folder, "route-ipv6.txt")],
            dns: FixtureSupport.result(folder, "dns.txt"),
            systemProxy: FixtureSupport.emptyProxy,
            networkInformation: FixtureSupport.emptyNWI
        )

        let snapshot = NetworkSnapshotParser.parse(evidence)
        let assessment = NetworkAssessment.evaluate(snapshot)

        #expect(snapshot.ipv4.path == .tunneled(interface: "utun9"))
        #expect(snapshot.ipv6.path == .physical(interface: "en0"))
        #expect(assessment.captureMode == .fullTunnel)
        #expect(assessment.overview == .attention)
        #expect(assessment.statusRows.first(where: { $0.id == "ipv6" })?.severity == .attention)
    }

    @Test("Include All Networks does not add a main status row")
    func captureScopeStaysOutOfMainRows() {
        let evidence = NetworkRawEvidence(
            networkServices: CommandResult(standardOutput: """
            * (Connected) PRIMARY VPN --> VPN "Primary VPN" [VPN:example.primary]
            """),
            tunnelStatuses: [
                "PRIMARY": CommandResult(standardOutput: """
                Connected
                InterfaceName : utun7
                IsPrimaryInterface : 1
                TunnelIncludeAllNetworksKey : 0
                """),
            ],
            ipv4Routes: ["default": CommandResult(standardOutput: "interface: utun7\n")],
            ipv6Routes: [
                "default": CommandResult(
                    standardError: "route: writing to routing socket: not in table\n",
                    terminationStatus: 0
                ),
            ],
            dns: CommandResult(standardOutput: """
            resolver #1
              nameserver[0] : 198.18.0.2
              if_index : 7 (utun7)
            """),
            systemProxy: FixtureSupport.emptyProxy
        )

        let assessment = NetworkAssessment.evaluate(NetworkSnapshotParser.parse(evidence))

        #expect(assessment.title == "全量 TUN 证据待补")
        #expect(assessment.statusRows.contains { $0.id == "capture-scope" } == false)
        #expect(assessment.detail == "Primary VPN · utun7")
    }

    @Test("DNS interface mismatch is reported independently")
    func dnsMismatch() {
        let folder = "dns-interface-mismatch"
        let route = FixtureSupport.result(folder, "route.txt")
        let evidence = NetworkRawEvidence(
            networkServices: FixtureSupport.result(folder, "nc-list.txt"),
            tunnelStatuses: ["SHADOW-UUID": FixtureSupport.result(folder, "nc-status.txt")],
            ipv4Routes: ["default": route],
            ipv6Routes: ["default": route],
            dns: FixtureSupport.result(folder, "dns.txt"),
            systemProxy: FixtureSupport.emptyProxy,
            networkInformation: FixtureSupport.emptyNWI
        )

        let snapshot = NetworkSnapshotParser.parse(evidence)
        let assessment = NetworkAssessment.evaluate(snapshot)

        #expect(snapshot.dns.path == .physical(interface: "en0"))
        #expect(assessment.overview == .attention)
        #expect(assessment.statusRows.first(where: { $0.id == "dns" })?.severity == .attention)
    }

    @Test("system and environment proxy settings stay separate from capture mode")
    func proxyResidue() {
        let proxy = NetworkSnapshotParser.parseSystemProxy("""
        <dictionary> {
          HTTPEnable : 1
          HTTPProxy : 127.0.0.1
          HTTPPort : 1082
          SOCKSEnable : 0
        }
        """)
        #expect(proxy.activeEntries == [
            SystemProxyEntry(kind: .http, host: "127.0.0.1", port: 1082),
        ])

        let residue = EnvironmentProxyResidue(
            process: ["HTTPS_PROXY": "http://127.0.0.1:1082"],
            launchd: ["ALL_PROXY": "socks5://127.0.0.1:1082"]
        )
        #expect(residue.state == .mixed)
    }
}
