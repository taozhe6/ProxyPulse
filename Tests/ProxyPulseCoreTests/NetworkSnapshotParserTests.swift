import Foundation
import Testing
@testable import ProxyPulseCore

@Suite("Network snapshot parser")
struct NetworkSnapshotParserTests {
    @Test("a connected Tailscale extension without an interface remains unverified")
    func primaryAndSecondaryTunnels() {
        let folder = "shadowrocket-primary-tailscale-secondary"
        let missingIPv6 = CommandResult(
            standardError: FixtureSupport.text(folder, "route-ipv6-missing.txt"),
            terminationStatus: 0
        )
        let evidence = NetworkRawEvidence(
            networkServices: FixtureSupport.result(folder, "nc-list.txt"),
            tunnelStatuses: [
                "SHADOW-UUID": FixtureSupport.result(folder, "nc-status-shadowrocket.txt"),
                "TAILSCALE-UUID": FixtureSupport.result(folder, "nc-status-tailscale.txt"),
            ],
            ipv4Routes: [
                "default": FixtureSupport.result(folder, "route-ipv4-default.txt"),
                "1.1.1.1": FixtureSupport.result(folder, "route-ipv4-target.txt"),
            ],
            ipv6Routes: [
                "default": missingIPv6,
                "2606:4700:4700::1111": missingIPv6,
            ],
            dns: FixtureSupport.result(folder, "dns.txt"),
            systemProxy: FixtureSupport.result(folder, "proxy.txt"),
            networkInformation: FixtureSupport.result(folder, "nwi.txt")
        )

        let snapshot = NetworkSnapshotParser.parse(evidence, capturedAt: Date(timeIntervalSince1970: 1))

        #expect(snapshot.primaryTunnel?.name == "Shadowrocket")
        #expect(snapshot.primaryTunnel?.interfaceName == "utun7")
        #expect(snapshot.secondaryTunnels.isEmpty)
        #expect(snapshot.unverifiedTunnels.map(\.name) == ["Tailscale"])
        #expect(snapshot.ipv4.path == .tunneled(interface: "utun7"))
        #expect(snapshot.ipv6.path == .unavailable)
        #expect(snapshot.ipv6.evidenceSources == [
            "公网路由查询均无可用路由",
            "scutil --nwi（接口辅助）",
        ])
        #expect(snapshot.dns.path == .tunneled(interface: "utun7"))
        #expect(snapshot.dns.usesFakeIPRange)
        #expect(snapshot.dns.globalResolvers.count == 1)
        #expect(snapshot.dns.scopedResolvers.first?.interfaceName == "en0")
        #expect(!snapshot.systemProxy.isActive)

        let assessment = NetworkAssessment.evaluate(snapshot)
        #expect(assessment.captureMode == .fullTunnel)
        #expect(assessment.overview == .healthy)
        #expect(assessment.title == "全量 TUN 正常")
        #expect(assessment.statusRows.contains { $0.id == "capture-scope" } == false)
        #expect(assessment.statusRows.first { $0.id == "ipv6" }?.value == "不可用")
    }

    @Test("a Tailscale address verifies the auxiliary data plane")
    func tailscaleAddressVerifiesAuxiliaryTunnel() {
        let evidence = NetworkRawEvidence(
            networkServices: CommandResult(standardOutput: """
            Available network connection services in the current set (*=enabled):
            * (Connected) SHADOW VPN (com.liguangming.Shadowrocket) "Shadowrocket" [VPN:com.liguangming.Shadowrocket]
            * (Connected) TAILSCALE VPN (io.tailscale.ipn.macos) "Tailscale" [VPN:io.tailscale.ipn.macos]
            """),
            tunnelStatuses: [
                "SHADOW": CommandResult(standardOutput: "Connected\nInterfaceName : utun7\nIsPrimaryInterface : 1\n"),
                "TAILSCALE": CommandResult(standardOutput: "Connected\nIsPrimaryInterface : 0\n"),
            ],
            ipv4Routes: ["default": CommandResult(standardOutput: "interface: utun7\n")],
            ipv6Routes: [:],
            dns: CommandResult(),
            systemProxy: FixtureSupport.emptyProxy,
            interfaces: [
                NetworkInterface(
                    name: "utun4",
                    isUp: true,
                    isRunning: true,
                    isPointToPoint: true,
                    isLoopback: false,
                    addresses: ["100.101.102.103", "fd7a:115c:a1e0::1234"]
                ),
            ]
        )

        let snapshot = NetworkSnapshotParser.parse(evidence)

        #expect(snapshot.secondaryTunnels.map(\.name) == ["Tailscale"])
        #expect(snapshot.secondaryTunnels.first?.interfaceName == "utun4")
        #expect(snapshot.unverifiedTunnels.isEmpty)
    }

    @Test("a generic CGNAT address does not verify a Tailscale data plane")
    func genericCGNATAddressRemainsUnverified() {
        let evidence = NetworkRawEvidence(
            networkServices: CommandResult(standardOutput: """
            Available network connection services in the current set (*=enabled):
            * (Connected) TAILSCALE VPN (io.tailscale.ipn.macos) "Tailscale" [VPN:io.tailscale.ipn.macos]
            """),
            tunnelStatuses: [
                "TAILSCALE": CommandResult(standardOutput: "Connected\nIsPrimaryInterface : 0\n"),
            ],
            ipv4Routes: [:],
            ipv6Routes: [:],
            dns: CommandResult(),
            systemProxy: FixtureSupport.emptyProxy,
            interfaces: [
                NetworkInterface(
                    name: "utun4",
                    isUp: true,
                    isRunning: true,
                    isPointToPoint: true,
                    isLoopback: false,
                    addresses: ["100.101.102.103"]
                ),
            ]
        )

        let snapshot = NetworkSnapshotParser.parse(evidence)

        #expect(snapshot.secondaryTunnels.isEmpty)
        #expect(snapshot.unverifiedTunnels.map(\.name) == ["Tailscale"])
    }

    @Test("route text reporting not in table is a failed observation even with exit zero")
    func notInTableIsFailure() {
        let result = CommandResult(
            standardError: FixtureSupport.text(
                "shadowrocket-primary-tailscale-secondary",
                "route-ipv6-missing.txt"
            ),
            terminationStatus: 0
        )
        let route = NetworkSnapshotParser.parseRoute(destination: "default", result: result)
        #expect(route.interfaceName == nil)
        #expect(route.failure == "not in table")
    }

    @Test("global resolver determines DNS path while scoped resolver remains evidence")
    func scopedResolverDoesNotOverrideGlobalResolver() {
        let resolvers = NetworkSnapshotParser.parseDNSResolvers(
            FixtureSupport.text("shadowrocket-primary-tailscale-secondary", "dns.txt")
        )
        #expect(resolvers.count == 2)
        #expect(resolvers.first?.interfaceName == "utun7")
        #expect(resolvers.first?.isScoped == false)
        #expect(resolvers.last?.interfaceName == "en0")
        #expect(resolvers.last?.isScoped == true)
    }

    @Test("primary flag and effective route disagreement remains indeterminate")
    func primaryRouteDisagreement() {
        let list = """
        * (Connected) PRIMARY VPN --> VPN       "Primary VPN" [VPN:example.primary]
        * (Connected) SECONDARY VPN --> VPN       "Secondary VPN" [VPN:example.secondary]
        """
        let evidence = NetworkRawEvidence(
            networkServices: CommandResult(standardOutput: list),
            tunnelStatuses: [
                "PRIMARY": CommandResult(standardOutput: "Connected\nInterfaceName : utun7\nIsPrimaryInterface : 1\n"),
                "SECONDARY": CommandResult(standardOutput: "Connected\nInterfaceName : utun4\nIsPrimaryInterface : 0\n"),
            ],
            ipv4Routes: ["default": CommandResult(standardOutput: "interface: utun4\n")],
            ipv6Routes: [:],
            dns: CommandResult(),
            systemProxy: FixtureSupport.emptyProxy
        )

        let snapshot = NetworkSnapshotParser.parse(evidence)
        #expect(snapshot.primaryTunnel == nil)
        #expect(snapshot.secondaryTunnels.map(\.name) == ["Secondary VPN"])
        #expect(!snapshot.secondaryTunnels.contains { $0.isPrimaryInterface == true })
        #expect(snapshot.unverifiedTunnels.count > 0)
        #expect(snapshot.unverifiedTunnels.map(\.name) == ["Primary VPN"])
        #expect(snapshot.unverifiedTunnels.first?.interfaceName == "utun7")
        #expect(snapshot.unverifiedTunnels.first?.isPrimaryInterface == true)
        #expect(NetworkAssessment.evaluate(snapshot).captureMode == .indeterminate)
    }

    @Test("multiple primary flags move every primary candidate into pending verification")
    func multiplePrimaryCandidatesRemainPending() {
        let list = """
        * (Connected) FIRST VPN --> VPN       "First VPN" [VPN:example.first]
        * (Connected) SECOND VPN --> VPN      "Second VPN" [VPN:example.second]
        """
        let evidence = NetworkRawEvidence(
            networkServices: CommandResult(standardOutput: list),
            tunnelStatuses: [
                "FIRST": CommandResult(standardOutput: "Connected\nInterfaceName : utun7\nIsPrimaryInterface : 1\n"),
                "SECOND": CommandResult(standardOutput: "Connected\nInterfaceName : utun8\nIsPrimaryInterface : 1\n"),
            ],
            ipv4Routes: ["default": CommandResult(standardOutput: "interface: en0\n")],
            ipv6Routes: [:],
            dns: CommandResult(),
            systemProxy: FixtureSupport.emptyProxy
        )

        let snapshot = NetworkSnapshotParser.parse(evidence)

        #expect(snapshot.primaryTunnel == nil)
        #expect(snapshot.secondaryTunnels.isEmpty)
        #expect(snapshot.unverifiedTunnels.map(\.name) == ["First VPN", "Second VPN"])
    }

    @Test("service interface ignores earlier physical excluded-route fields")
    func excludedRouteInterface() {
        let services = NetworkSnapshotParser.parseTunnelServices(
            list: """
            Available network connection services in the current set (*=enabled):
            * (Connected) 11111111-1111-1111-1111-111111111111 VPN (example.provider) "Primary" [VPN:example.provider]
            """,
            statuses: [
                "11111111-1111-1111-1111-111111111111": CommandResult(standardOutput: """
                Connected
                Extended Status <dictionary> {
                  IPv4 : <dictionary> {
                    ExcludedRoutes : <array> {
                      0 : <dictionary> {
                        InterfaceName : en0
                      }
                    }
                    InterfaceName : utun7
                  }
                  IsPrimaryInterface : 1
                }
                """),
            ]
        )

        #expect(services.first?.interfaceName == "utun7")
        #expect(services.first?.isPrimaryInterface == true)
    }

    @Test("listener evidence separates loopback from exposed sockets")
    func listenerExposure() {
        let listeners = NetworkSnapshotParser.parseLocalListeners("""
        p85676
        cMacPacketTunnel
        f23
        n127.0.0.1:1082
        f24
        n[::1]:1082
        p633
        cControlCenter
        f9
        n*:7000
        p1220
        cnode
        f12
        n192.168.1.8:4600
        """)

        #expect(listeners.count == 4)
        #expect(listeners.filter { $0.exposure == .loopback }.count == 2)
        #expect(listeners.contains { $0.endpoint == "*:7000" && $0.exposure == .allInterfaces })
        #expect(listeners.contains { $0.endpoint == "192.168.1.8:4600" && $0.exposure == .localNetwork })
    }

    @Test("proxy assets separate active, process-scoped, and dormant settings")
    func proxyAssetClassification() {
        let system = SystemProxySnapshot(activeEntries: [
            SystemProxyEntry(kind: .http, host: "127.0.0.1", port: 1082),
        ])
        let residue = EnvironmentProxyResidue(
            process: ["HTTPS_PROXY": "http://127.0.0.1:1082"],
            launchd: [:]
        )
        let settings: [NetworkSetupProxyKey: CommandResult] = [
            NetworkSetupProxyKey(service: "Wi-Fi", kind: .http): CommandResult(standardOutput: """
            Enabled: Yes
            Server: 127.0.0.1
            Port: 1082
            """),
            NetworkSetupProxyKey(service: "Wi-Fi", kind: .pac): CommandResult(standardOutput: """
            URL: http://127.0.0.1:33331/commands/pac
            Enabled: No
            """),
            NetworkSetupProxyKey(service: "Shadowrocket", kind: .pac): CommandResult(standardOutput: """
            URL: (null)
            Enabled: No
            """),
        ]
        let assets = NetworkSnapshotParser.parseProxyAssets(
            systemProxy: system,
            residue: residue,
            servicesOutput: """
            An asterisk (*) denotes that a network service is disabled.
            Wi-Fi
            """,
            settings: settings
        )

        #expect(assets.filter { $0.state == .active }.count == 1)
        #expect(assets.filter { $0.state == .processScoped }.count == 1)
        #expect(assets.filter { $0.state == .dormant }.count == 1)
        #expect(assets.contains { $0.endpoint == "http://127.0.0.1:33331/commands/pac" })
    }

    @Test("NWI provides the auxiliary IPv6 path when route get has no table entry")
    func networkInformationAuxiliaryPath() {
        let info = NetworkSnapshotParser.parseNetworkInformation("""
        Network information

        IPv4 network interface information
           utun7 : flags      : 0x7 (IPv4,IPv6,DNS)
                   address    : 198.18.0.1
                   VPN server : 127.0.0.1
                   reach      : 0x00000003 (Reachable,Transient Connection)

        IPv6 network interface information
           utun7 : flags      : 0x7 (IPv4,IPv6,DNS)
                   address    : fd00:1234:ffff::10
                   VPN server : 127.0.0.1
                   reach      : 0x00000003 (Reachable,Transient Connection)
             en0 : flags      : 0x7 (IPv4,IPv6,DNS)
                   address    : 2001:db8::10
                   reach      : 0x00000002 (Reachable)
        """)

        #expect(info.ipv6.map(\.name) == ["utun7", "en0"])
        #expect(info.ipv6.first?.address == "fd00:1234:ffff::10")
        #expect(info.ipv6.first?.isReachable == true)
        #expect(info.ipv6.first?.isTransient == true)
        #expect(info.ipv6.first?.isVPN == true)
    }

    @Test("unreachable NWI entries do not override the effective IPv6 interface")
    func unreachableNWIEntry() {
        let parsed = NetworkSnapshotParser.parseNetworkInformation("""
        IPv6 network interface information
           en0 : flags      : 0x5 (IPv4,IPv6)
             address        : 2001:db8::20
             reach          :
           utun7 : flags    : 0x7 (IPv4,IPv6,DNS)
             address        : fd00:1234:ffff::10
             reach          : Reachable,Transient Connection
        """)

        #expect(parsed.ipv6.count == 2)
        #expect(!parsed.ipv6[0].isReachable)
        #expect(parsed.ipv6[1].isReachable)
    }

    @Test("Not Reachable stays unavailable as auxiliary evidence")
    func notReachableNWIEntry() {
        let parsed = NetworkSnapshotParser.parseNetworkInformation("""
        IPv6 network interface information
           utun7 : flags    : 0x7 (IPv4,IPv6,DNS)
             address        : fd00:1234:ffff::10
             reach          : 0x00000000 (Not Reachable)
        """)

        #expect(parsed.ipv6.first?.hasReachabilityEvidence == true)
        #expect(parsed.ipv6.first?.isReachable == false)
    }

    @Test("IPv6 route table exposes every scoped default interface")
    func ipv6RouteTableDefaults() {
        let interfaces = NetworkSnapshotParser.parseIPv6DefaultInterfaces("""
        Routing tables
        Internet6:
        Destination Gateway Flags Netif Expire
        default fe80::1%en0 UGcIg en0 1195
        default fe80::%utun0 UGcIg utun0
        default fe80::%utun0 UGcIg utun0
        """)

        #expect(interfaces == ["en0", "utun0"])
    }

    @Test("effective IPv6 routes take precedence over reachable NWI interfaces")
    func effectiveIPv6RoutePrecedesNWI() {
        let evidence = NetworkRawEvidence(
            networkServices: CommandResult(standardOutput: """
            * (Connected) PRIMARY VPN --> VPN "Primary VPN" [VPN:example.primary]
            """),
            tunnelStatuses: [
                "PRIMARY": CommandResult(standardOutput: "Connected\nInterfaceName : utun7\nIsPrimaryInterface : 1\n"),
            ],
            ipv4Routes: [:],
            ipv6Routes: ["default": CommandResult(standardOutput: "interface: en0\n")],
            dns: CommandResult(),
            systemProxy: FixtureSupport.emptyProxy,
            networkInformation: CommandResult(standardOutput: """
            IPv6 network interface information
               utun7 : flags : 0x7 (IPv4,IPv6,DNS)
                 address     : fd00:1234:ffff::10
                 reach       : 0x00000003 (Reachable,Transient Connection)
            """)
        )

        let snapshot = NetworkSnapshotParser.parse(evidence)

        #expect(snapshot.ipv6.path == .physical(interface: "en0"))
        #expect(snapshot.ipv6.evidenceSources == ["有效路由"])
    }

    @Test("reachable NWI interfaces remain auxiliary without an effective route")
    func nwiCrossChecksTunnelStatusInterface() {
        let evidence = NetworkRawEvidence(
            networkServices: CommandResult(standardOutput: """
            * (Connected) PRIMARY VPN --> VPN "Primary VPN" [VPN:example.primary]
            """),
            tunnelStatuses: [
                "PRIMARY": CommandResult(standardOutput: "Connected\nInterfaceName : utun7\nIsPrimaryInterface : 1\n"),
            ],
            ipv4Routes: [:],
            ipv6Routes: [:],
            dns: CommandResult(),
            systemProxy: FixtureSupport.emptyProxy,
            networkInformation: CommandResult(standardOutput: """
            IPv6 network interface information
                 en0 : flags : 0x7 (IPv4,IPv6,DNS)
                   address   : 2001:db8::10
                   reach     : 0x00000002 (Reachable)
               utun7 : flags : 0x7 (IPv4,IPv6,DNS)
                   reach     : 0x00000003 (Reachable,Transient Connection)
               utun4 : flags : 0x7 (IPv4,IPv6,DNS)
                   address   : fd00:1234:ffff::20
                   reach     : 0x00000000 (Not Reachable)
            """)
        )

        let snapshot = NetworkSnapshotParser.parse(evidence)

        #expect(snapshot.primaryTunnel?.interfaceName == "utun7")
        #expect(snapshot.ipv6.path == .ambiguous(interfaces: ["en0", "utun7"]))
        #expect(snapshot.ipv6.evidenceSources == ["scutil --nwi（接口辅助）"])
    }

    @Test("NWI-only IPv6 evidence remains auxiliary and attention")
    func nwiOnlyIPv6EvidenceRemainsAuxiliary() {
        let evidence = NetworkRawEvidence(
            networkServices: CommandResult(),
            ipv4Routes: [:],
            ipv6Routes: [:],
            dns: CommandResult(),
            systemProxy: FixtureSupport.emptyProxy,
            networkInformation: CommandResult(standardOutput: """
            IPv6 network interface information
               utun7 : flags : 0x7 (IPv4,IPv6,DNS)
                 address     : fd00:1234:ffff::10
                 reach       : 0x00000003 (Reachable,Transient Connection)
            """)
        )

        let snapshot = NetworkSnapshotParser.parse(evidence)
        let row = NetworkAssessment.evaluate(snapshot).statusRows.first { $0.id == "ipv6" }

        #expect(snapshot.ipv6.path == .ambiguous(interfaces: ["utun7"]))
        #expect(snapshot.ipv6.evidenceSources == ["scutil --nwi（接口辅助）"])
        #expect(row?.severity == .attention)
    }

    @Test("IPv6 route-table listing stays informational when effective route is absent")
    func ipv6RouteTableDoesNotReplaceEffectiveRoute() {
        let evidence = NetworkRawEvidence(
            networkServices: CommandResult(),
            ipv4Routes: [:],
            ipv6Routes: [:],
            dns: CommandResult(),
            systemProxy: FixtureSupport.emptyProxy,
            networkInformation: CommandResult(standardOutput: "Network information\n"),
            ipv6RouteTable: CommandResult(standardOutput: """
            Routing tables
            Internet6:
            Destination Gateway Flags Netif Expire
            default fe80::%utun7 UGcIg utun7
            """),
            interfaces: [
                NetworkInterface(
                    name: "utun7",
                    isUp: true,
                    isRunning: true,
                    isPointToPoint: true,
                    isLoopback: false,
                    addresses: ["fd00:1234:ffff::10"]
                ),
            ]
        )

        let snapshot = NetworkSnapshotParser.parse(evidence)

        #expect(snapshot.ipv6.path == .ambiguous(interfaces: []))
        #expect(snapshot.ipv6.evidenceSources.isEmpty)
        #expect(snapshot.ipv6DefaultInterfaces == ["utun7"])
    }

    @Test("IPv6-only default route can identify the primary tunnel")
    func ipv6OnlyDefaultRouteSelectsPrimaryTunnel() {
        let evidence = NetworkRawEvidence(
            networkServices: CommandResult(standardOutput: """
            * (Connected) IPV6-ONLY VPN --> VPN "IPv6 Tunnel" [VPN:example.ipv6]
            """),
            tunnelStatuses: [
                "IPV6-ONLY": CommandResult(standardOutput: "Connected\nInterfaceName : utun12\n"),
            ],
            ipv4Routes: [:],
            ipv6Routes: ["default": CommandResult(standardOutput: "interface: utun12\n")],
            dns: CommandResult(),
            systemProxy: FixtureSupport.emptyProxy
        )

        let snapshot = NetworkSnapshotParser.parse(evidence)

        #expect(snapshot.primaryTunnel?.name == "IPv6 Tunnel")
        #expect(snapshot.primaryTunnel?.interfaceName == "utun12")
        #expect(snapshot.ipv6.path == .tunneled(interface: "utun12"))
        #expect(snapshot.ipv6.evidenceSources == ["有效路由"])
    }

    @Test("a confirmed IPv6 no-route result remains unavailable when auxiliary collection fails")
    func confirmedIPv6NoRouteWithFailedAuxiliaryCollection() {
        let folder = "shadowrocket-primary-tailscale-secondary"
        let missingIPv6 = CommandResult(
            standardError: "route: writing to routing socket: not in table\n",
            terminationStatus: 0
        )
        let evidence = NetworkRawEvidence(
            networkServices: FixtureSupport.result(folder, "nc-list.txt"),
            tunnelStatuses: [
                "SHADOW-UUID": FixtureSupport.result(folder, "nc-status-shadowrocket.txt"),
            ],
            ipv4Routes: ["default": FixtureSupport.result(folder, "route-ipv4-default.txt")],
            ipv6Routes: ["default": missingIPv6],
            dns: FixtureSupport.result(folder, "dns.txt"),
            systemProxy: FixtureSupport.emptyProxy,
            networkInformation: CommandResult(terminationStatus: 1),
            ipv6RouteTable: CommandResult(terminationStatus: 1),
            interfaces: []
        )

        let snapshot = NetworkSnapshotParser.parse(evidence)
        #expect(snapshot.ipv6.path == .unavailable)
        #expect(snapshot.ipv6.evidenceSources == ["公网路由查询均无可用路由"])
        #expect(NetworkAssessment.evaluate(snapshot).overview == .healthy)
    }
}
