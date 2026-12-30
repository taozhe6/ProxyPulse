import Foundation
import Darwin

// MARK: - Injectable command execution

public struct CommandRequest: Hashable, Sendable {
    public let executableURL: URL
    public let arguments: [String]
    public let timeout: TimeInterval

    public init(executableURL: URL, arguments: [String] = [], timeout: TimeInterval = 2) {
        self.executableURL = executableURL
        self.arguments = arguments
        self.timeout = timeout
    }
}

public struct CommandResult: Equatable, Sendable {
    public let standardOutput: String
    public let standardError: String
    public let terminationStatus: Int32?
    public let timedOut: Bool
    public let launchError: String?

    public init(
        standardOutput: String = "",
        standardError: String = "",
        terminationStatus: Int32? = 0,
        timedOut: Bool = false,
        launchError: String? = nil
    ) {
        self.standardOutput = standardOutput
        self.standardError = standardError
        self.terminationStatus = terminationStatus
        self.timedOut = timedOut
        self.launchError = launchError
    }

    public var combinedOutput: String {
        [standardOutput, standardError].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    public var succeeded: Bool {
        launchError == nil && !timedOut && terminationStatus == 0
    }
}

public protocol CommandRunning: Sendable {
    func run(_ command: CommandRequest) async -> CommandResult
}

public final class SystemCommandRunner: CommandRunning, @unchecked Sendable {
    public init() {}

    public func run(_ command: CommandRequest) async -> CommandResult {
        let worker = Task.detached(priority: .utility) {
            Self.runBlocking(command)
        }
        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private static func runBlocking(_ command: CommandRequest) -> CommandResult {
        let process = Process()
        let standardOutput = Pipe()
        let standardError = Pipe()
        process.executableURL = command.executableURL
        process.arguments = command.arguments
        process.standardOutput = standardOutput
        process.standardError = standardError
        var environment = ProcessInfo.processInfo.environment
        environment["LC_ALL"] = "C"
        environment["LANG"] = "C"
        process.environment = environment

        do {
            try process.run()
        } catch {
            return CommandResult(terminationStatus: nil, launchError: error.localizedDescription)
        }

        let outputBox = ProcessOutputBox()
        let readers = DispatchGroup()
        readers.enter()
        Thread.detachNewThread {
            autoreleasepool {
                outputBox.setStandardOutput(standardOutput.fileHandleForReading.readDataToEndOfFile())
            }
            readers.leave()
        }
        readers.enter()
        Thread.detachNewThread {
            autoreleasepool {
                outputBox.setStandardError(standardError.fileHandleForReading.readDataToEndOfFile())
            }
            readers.leave()
        }

        let deadline = Date().addingTimeInterval(max(0.05, command.timeout))
        while process.isRunning && Date() < deadline && !Task.isCancelled {
            usleep(10_000)
        }
        let timedOut = process.isRunning && !Task.isCancelled && Date() >= deadline
        if process.isRunning {
            process.terminate()
            usleep(100_000)
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
        process.waitUntilExit()
        readers.wait()

        let data = outputBox.values
        return CommandResult(
            standardOutput: String(data: data.output, encoding: .utf8) ?? "",
            standardError: String(data: data.error, encoding: .utf8) ?? "",
            terminationStatus: process.terminationStatus,
            timedOut: timedOut
        )
    }
}

private final class ProcessOutputBox: @unchecked Sendable {
    private let lock = NSLock()
    private var output = Data()
    private var error = Data()

    func setStandardOutput(_ data: Data) {
        lock.lock(); defer { lock.unlock() }
        output = data
    }

    func setStandardError(_ data: Data) {
        lock.lock(); defer { lock.unlock() }
        error = data
    }

    var values: (output: Data, error: Data) {
        lock.lock(); defer { lock.unlock() }
        return (output, error)
    }
}

// MARK: - Snapshot model

public enum AddressFamily: String, Equatable, Sendable {
    case ipv4
    case ipv6
}

public enum ConnectionState: String, Equatable, Sendable {
    case connected
    case connecting
    case disconnected
    case unknown
}

public struct TunnelService: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let provider: String?
    public let enabled: Bool
    public let state: ConnectionState
    public let interfaceName: String?
    public let isPrimaryInterface: Bool?
    public let includesAllNetworks: Bool?
    public let serverAddress: String?

    public init(
        id: String,
        name: String,
        provider: String? = nil,
        enabled: Bool = true,
        state: ConnectionState,
        interfaceName: String? = nil,
        isPrimaryInterface: Bool? = nil,
        includesAllNetworks: Bool? = nil,
        serverAddress: String? = nil
    ) {
        self.id = id
        self.name = name
        self.provider = provider
        self.enabled = enabled
        self.state = state
        self.interfaceName = interfaceName
        self.isPrimaryInterface = isPrimaryInterface
        self.includesAllNetworks = includesAllNetworks
        self.serverAddress = serverAddress
    }
}

public struct NetworkInterface: Equatable, Sendable {
    public let name: String
    public let isUp: Bool
    public let isRunning: Bool
    public let isPointToPoint: Bool
    public let isLoopback: Bool
    public let addresses: [String]

    public init(
        name: String,
        isUp: Bool,
        isRunning: Bool,
        isPointToPoint: Bool,
        isLoopback: Bool,
        addresses: [String]
    ) {
        self.name = name
        self.isUp = isUp
        self.isRunning = isRunning
        self.isPointToPoint = isPointToPoint
        self.isLoopback = isLoopback
        self.addresses = addresses
    }
}

public struct RouteObservation: Equatable, Sendable {
    public let destination: String
    public let interfaceName: String?
    public let gateway: String?
    public let failure: String?

    public init(destination: String, interfaceName: String?, gateway: String? = nil, failure: String? = nil) {
        self.destination = destination
        self.interfaceName = interfaceName
        self.gateway = gateway
        self.failure = failure
    }
}

public enum NetworkPath: Equatable, Sendable {
    case tunneled(interface: String)
    case physical(interface: String)
    case unavailable
    case ambiguous(interfaces: [String])
}

public struct AddressFamilySnapshot: Equatable, Sendable {
    public let family: AddressFamily
    public let path: NetworkPath
    public let routes: [RouteObservation]
    public let evidenceSources: [String]

    public init(
        family: AddressFamily,
        path: NetworkPath,
        routes: [RouteObservation],
        evidenceSources: [String] = []
    ) {
        self.family = family
        self.path = path
        self.routes = routes
        self.evidenceSources = evidenceSources
    }
}

public struct ReachabilityInterface: Equatable, Sendable {
    public let family: AddressFamily
    public let name: String
    public let address: String?
    public let isReachable: Bool
    public let hasReachabilityEvidence: Bool
    public let isTransient: Bool
    public let isVPN: Bool

    public init(
        family: AddressFamily,
        name: String,
        address: String?,
        isReachable: Bool,
        hasReachabilityEvidence: Bool = true,
        isTransient: Bool,
        isVPN: Bool
    ) {
        self.family = family
        self.name = name
        self.address = address
        self.isReachable = isReachable
        self.hasReachabilityEvidence = hasReachabilityEvidence
        self.isTransient = isTransient
        self.isVPN = isVPN
    }
}

public struct NetworkInformationSnapshot: Equatable, Sendable {
    public let ipv4: [ReachabilityInterface]
    public let ipv6: [ReachabilityInterface]

    public init(ipv4: [ReachabilityInterface], ipv6: [ReachabilityInterface]) {
        self.ipv4 = ipv4
        self.ipv6 = ipv6
    }
}

public struct DNSResolver: Equatable, Sendable {
    public let index: Int
    public let nameservers: [String]
    public let interfaceName: String?
    public let domain: String?
    public let order: Int?
    public let isScoped: Bool

    public init(
        index: Int,
        nameservers: [String],
        interfaceName: String?,
        domain: String? = nil,
        order: Int? = nil,
        isScoped: Bool
    ) {
        self.index = index
        self.nameservers = nameservers
        self.interfaceName = interfaceName
        self.domain = domain
        self.order = order
        self.isScoped = isScoped
    }
}

public struct DNSSnapshot: Equatable, Sendable {
    public let path: NetworkPath
    public let globalResolvers: [DNSResolver]
    public let scopedResolvers: [DNSResolver]
    public let usesFakeIPRange: Bool

    public init(
        path: NetworkPath,
        globalResolvers: [DNSResolver],
        scopedResolvers: [DNSResolver],
        usesFakeIPRange: Bool
    ) {
        self.path = path
        self.globalResolvers = globalResolvers
        self.scopedResolvers = scopedResolvers
        self.usesFakeIPRange = usesFakeIPRange
    }
}

public enum SystemProxyKind: String, Equatable, Hashable, Sendable {
    case http
    case https
    case socks
    case pac
    case autoDiscovery
}

public struct NetworkSetupProxyKey: Hashable, Sendable {
    public let service: String
    public let kind: SystemProxyKind

    public init(service: String, kind: SystemProxyKind) {
        self.service = service
        self.kind = kind
    }
}

public struct NetworkServiceDescriptor: Equatable, Sendable {
    public let name: String
    public let isDisabled: Bool

    public init(name: String, isDisabled: Bool) {
        self.name = name
        self.isDisabled = isDisabled
    }
}

public enum ProxyAssetState: String, Equatable, Hashable, Sendable {
    case active
    case processScoped
    case dormant
    case uncertain
}

public struct ProxyAsset: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let kind: SystemProxyKind
    public let state: ProxyAssetState
    public let source: String
    public let endpoint: String?

    public init(
        id: String,
        name: String,
        kind: SystemProxyKind,
        state: ProxyAssetState,
        source: String,
        endpoint: String?
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.state = state
        self.source = source
        self.endpoint = endpoint
    }
}

public struct SystemProxyEntry: Equatable, Sendable {
    public let kind: SystemProxyKind
    public let host: String?
    public let port: Int?
    public let url: String?

    public init(kind: SystemProxyKind, host: String? = nil, port: Int? = nil, url: String? = nil) {
        self.kind = kind
        self.host = host
        self.port = port
        self.url = url
    }
}

public struct SystemProxySnapshot: Equatable, Sendable {
    public let activeEntries: [SystemProxyEntry]
    public var isActive: Bool { !activeEntries.isEmpty }

    public init(activeEntries: [SystemProxyEntry]) {
        self.activeEntries = activeEntries
    }
}

public enum ListenerExposure: String, Equatable, Sendable {
    case loopback
    case localNetwork
    case allInterfaces
    case unknown
}

public struct LocalListener: Identifiable, Equatable, Sendable {
    public var id: String { "\(processIdentifier):\(endpoint)" }
    public let processIdentifier: Int
    public let processName: String
    public let endpoint: String
    public let exposure: ListenerExposure

    public init(
        processIdentifier: Int,
        processName: String,
        endpoint: String,
        exposure: ListenerExposure
    ) {
        self.processIdentifier = processIdentifier
        self.processName = processName
        self.endpoint = endpoint
        self.exposure = exposure
    }
}

public enum EnvironmentResidueState: String, Equatable, Sendable {
    case clean
    case processScoped
    case launchdScoped
    case mixed
}

public struct EnvironmentProxyResidue: Equatable, Sendable {
    public let process: [String: String]
    public let launchd: [String: String]
    public let state: EnvironmentResidueState

    public init(process: [String: String], launchd: [String: String]) {
        self.process = process
        self.launchd = launchd
        switch (process.isEmpty, launchd.isEmpty) {
        case (true, true): state = .clean
        case (false, true): state = .processScoped
        case (true, false): state = .launchdScoped
        case (false, false): state = .mixed
        }
    }
}

public enum DiagnosticSeverity: String, Equatable, Sendable {
    case info
    case warning
    case error
}

public struct DiagnosticIssue: Equatable, Sendable {
    public let source: String
    public let message: String
    public let severity: DiagnosticSeverity

    public init(source: String, message: String, severity: DiagnosticSeverity) {
        self.source = source
        self.message = message
        self.severity = severity
    }
}

public struct NetworkRawEvidence: Equatable, Sendable {
    public let networkServices: CommandResult
    public let tunnelStatuses: [String: CommandResult]
    public let ipv4Routes: [String: CommandResult]
    public let ipv6Routes: [String: CommandResult]
    public let dns: CommandResult
    public let systemProxy: CommandResult
    public let networkSetupServices: CommandResult
    public let networkSetupProxySettings: [NetworkSetupProxyKey: CommandResult]
    public let networkInformation: CommandResult
    public let ipv6RouteTable: CommandResult
    public let listeningSockets: CommandResult
    public let launchdEnvironment: [String: CommandResult]
    public let processEnvironment: [String: String]
    public let interfaces: [NetworkInterface]

    public init(
        networkServices: CommandResult,
        tunnelStatuses: [String: CommandResult] = [:],
        ipv4Routes: [String: CommandResult],
        ipv6Routes: [String: CommandResult],
        dns: CommandResult,
        systemProxy: CommandResult,
        networkSetupServices: CommandResult = CommandResult(),
        networkSetupProxySettings: [NetworkSetupProxyKey: CommandResult] = [:],
        networkInformation: CommandResult = CommandResult(),
        ipv6RouteTable: CommandResult = CommandResult(),
        listeningSockets: CommandResult = CommandResult(),
        launchdEnvironment: [String: CommandResult] = [:],
        processEnvironment: [String: String] = [:],
        interfaces: [NetworkInterface] = []
    ) {
        self.networkServices = networkServices
        self.tunnelStatuses = tunnelStatuses
        self.ipv4Routes = ipv4Routes
        self.ipv6Routes = ipv6Routes
        self.dns = dns
        self.systemProxy = systemProxy
        self.networkSetupServices = networkSetupServices
        self.networkSetupProxySettings = networkSetupProxySettings
        self.networkInformation = networkInformation
        self.ipv6RouteTable = ipv6RouteTable
        self.listeningSockets = listeningSockets
        self.launchdEnvironment = launchdEnvironment
        self.processEnvironment = processEnvironment
        self.interfaces = interfaces
    }
}

public struct NetworkSnapshot: Equatable, Sendable {
    public let capturedAt: Date
    public let primaryTunnel: TunnelService?
    public let secondaryTunnels: [TunnelService]
    public let unverifiedTunnels: [TunnelService]
    public let ipv4: AddressFamilySnapshot
    public let ipv6: AddressFamilySnapshot
    public let dns: DNSSnapshot
    public let networkInformation: NetworkInformationSnapshot
    public let ipv6DefaultInterfaces: [String]
    public let systemProxy: SystemProxySnapshot
    public let envResidue: EnvironmentProxyResidue
    public let proxyAssets: [ProxyAsset]
    public let listeners: [LocalListener]
    public let errors: [DiagnosticIssue]
    public let rawEvidence: NetworkRawEvidence

    public init(
        capturedAt: Date,
        primaryTunnel: TunnelService?,
        secondaryTunnels: [TunnelService],
        unverifiedTunnels: [TunnelService],
        ipv4: AddressFamilySnapshot,
        ipv6: AddressFamilySnapshot,
        dns: DNSSnapshot,
        networkInformation: NetworkInformationSnapshot,
        ipv6DefaultInterfaces: [String],
        systemProxy: SystemProxySnapshot,
        envResidue: EnvironmentProxyResidue,
        proxyAssets: [ProxyAsset],
        listeners: [LocalListener],
        errors: [DiagnosticIssue],
        rawEvidence: NetworkRawEvidence
    ) {
        self.capturedAt = capturedAt
        self.primaryTunnel = primaryTunnel
        self.secondaryTunnels = secondaryTunnels
        self.unverifiedTunnels = unverifiedTunnels
        self.ipv4 = ipv4
        self.ipv6 = ipv6
        self.dns = dns
        self.networkInformation = networkInformation
        self.ipv6DefaultInterfaces = ipv6DefaultInterfaces
        self.systemProxy = systemProxy
        self.envResidue = envResidue
        self.proxyAssets = proxyAssets
        self.listeners = listeners
        self.errors = errors
        self.rawEvidence = rawEvidence
    }
}

// MARK: - Parsers

public enum NetworkSnapshotParser {
    public static func parse(_ evidence: NetworkRawEvidence, capturedAt: Date = Date()) -> NetworkSnapshot {
        let route4 = parseRoutes(evidence.ipv4Routes)
        let route6 = parseRoutes(evidence.ipv6Routes)
        let networkInformation = parseNetworkInformation(evidence.networkInformation.standardOutput)
        let ipv6DefaultInterfaces = parseIPv6DefaultInterfaces(evidence.ipv6RouteTable.standardOutput)
        let services = parseTunnelServices(
            list: evidence.networkServices.standardOutput,
            statuses: evidence.tunnelStatuses
        ).map { enrichTunnelService($0, interfaces: evidence.interfaces) }
        let primary = selectPrimaryTunnel(from: services, routes: route4 + route6)
        let auxiliaryCandidates = services.filter {
            $0.state == .connected && $0.id != primary?.id
        }
        let secondary = auxiliaryCandidates.filter {
            $0.interfaceName != nil && $0.isPrimaryInterface != true
        }
        let unverified = auxiliaryCandidates.filter {
            $0.interfaceName == nil || $0.isPrimaryInterface == true
        }
        let ipv4Auxiliary = networkInformation.ipv4
            .filter { $0.isReachable && $0.hasReachabilityEvidence && $0.address != nil }
            .map(\.name)
        let ipv4UsesRoute = route4.contains { $0.interfaceName != nil }
        let ipv4 = AddressFamilySnapshot(
            family: .ipv4,
            path: assessPath(
                routes: route4,
                auxiliaryInterfaces: ipv4Auxiliary,
                primaryInterface: primary?.interfaceName,
                familyAvailable: true
            ),
            routes: route4,
            evidenceSources: ipv4UsesRoute ? ["有效路由"] : (ipv4Auxiliary.isEmpty ? [] : ["scutil --nwi"])
        )
        let ipv6Available = hasUsableIPv6(evidence.interfaces)
            || networkInformation.ipv6.contains {
                $0.isReachable && $0.hasReachabilityEvidence
            }
        let nwiIPv6SectionWasCollected = evidence.networkInformation.succeeded
            && evidence.networkInformation.standardOutput.contains("IPv6 network interface information")
        let ipv6AvailabilityKnown = !evidence.interfaces.isEmpty || nwiIPv6SectionWasCollected
        var seenIPv6Interfaces = Set<String>()
        var ipv6Auxiliary = networkInformation.ipv6.compactMap { interface -> String? in
            guard interface.isReachable,
                  interface.hasReachabilityEvidence,
                  seenIPv6Interfaces.insert(interface.name).inserted else { return nil }
            return interface.name
        }
        if let primaryInterface = primary?.interfaceName,
           let matchedIndex = ipv6Auxiliary.firstIndex(of: primaryInterface),
           matchedIndex != ipv6Auxiliary.startIndex {
            ipv6Auxiliary.swapAt(ipv6Auxiliary.startIndex, matchedIndex)
        }
        let ipv6AuxiliarySource = ipv6Auxiliary.isEmpty ? nil : "scutil --nwi"
        let ipv6UsesRoute = route6.contains { $0.interfaceName != nil }
        let ipv6HasConfirmedNoRoute = hasConfirmedNoRoute(route6)
        let ipv6Path = assessIPv6Path(
            routes: route6,
            auxiliaryInterfaces: ipv6Auxiliary,
            primaryInterface: primary?.interfaceName,
            familyAvailable: ipv6Available,
            familyAvailabilityKnown: ipv6AvailabilityKnown
        )
        let ipv6 = AddressFamilySnapshot(
            family: .ipv6,
            path: ipv6Path,
            routes: route6,
            evidenceSources: ipv6UsesRoute
                ? ["有效路由"]
                : ipv6EvidenceSources(
                    source: ipv6AuxiliarySource,
                    hasConfirmedNoRoute: ipv6HasConfirmedNoRoute
                )
        )
        let resolvers = parseDNSResolvers(evidence.dns.standardOutput)
        let globals = resolvers.filter { !$0.isScoped }
        let scoped = resolvers.filter(\.isScoped)
        let dnsPath = assessDNSPath(globals, primaryInterface: primary?.interfaceName)
        let fakeIP = globals.flatMap(\.nameservers).contains(where: isBenchmarkAddress)
        let proxy = parseSystemProxy(evidence.systemProxy.standardOutput)
        let processProxy = proxyVariables(in: evidence.processEnvironment)
        let launchdValues = evidence.launchdEnvironment.compactMapValues { result in
            let value = result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        }
        let residue = EnvironmentProxyResidue(process: processProxy, launchd: proxyVariables(in: launchdValues))
        let proxyAssets = parseProxyAssets(
            systemProxy: proxy,
            residue: residue,
            servicesOutput: evidence.networkSetupServices.standardOutput,
            settings: evidence.networkSetupProxySettings
        )
        let listeners = parseLocalListeners(evidence.listeningSockets.standardOutput)

        return NetworkSnapshot(
            capturedAt: capturedAt,
            primaryTunnel: primary,
            secondaryTunnels: secondary,
            unverifiedTunnels: unverified,
            ipv4: ipv4,
            ipv6: ipv6,
            dns: DNSSnapshot(
                path: dnsPath,
                globalResolvers: globals,
                scopedResolvers: scoped,
                usesFakeIPRange: fakeIP
            ),
            networkInformation: networkInformation,
            ipv6DefaultInterfaces: ipv6DefaultInterfaces,
            systemProxy: proxy,
            envResidue: residue,
            proxyAssets: proxyAssets,
            listeners: listeners,
            errors: collectIssues(evidence),
            rawEvidence: evidence
        )
    }

    public static func parseTunnelServices(
        list: String,
        statuses: [String: CommandResult] = [:]
    ) -> [TunnelService] {
        list.split(whereSeparator: \Character.isNewline).compactMap { rawLine in
            let line = String(rawLine)
            guard let openState = line.firstIndex(of: "("),
                  let closeState = line[openState...].firstIndex(of: ")"),
                  let firstQuote = line[closeState...].firstIndex(of: "\"") else { return nil }
            let afterQuote = line.index(after: firstQuote)
            guard let secondQuote = line[afterQuote...].firstIndex(of: "\"") else { return nil }
            let prefix = line[line.index(after: closeState)..<firstQuote]
                .trimmingCharacters(in: .whitespaces)
            guard let identifier = prefix.split(whereSeparator: \Character.isWhitespace).first.map(String.init) else {
                return nil
            }
            let name = String(line[afterQuote..<secondQuote])
            let provider: String? = {
                guard let left = line[secondQuote...].firstIndex(of: "["),
                      let right = line[left...].firstIndex(of: "]") else { return nil }
                return String(line[line.index(after: left)..<right])
            }()
            let listedState = connectionState(String(line[line.index(after: openState)..<closeState]))
            let result = statuses[identifier] ?? statuses[name]
            let statusOutput = result?.standardOutput ?? ""
            let statusState = statusOutput.split(whereSeparator: \Character.isNewline)
                .first.map { connectionState(String($0)) } ?? .unknown
            let state = statusState == .unknown ? listedState : statusState
            return TunnelService(
                id: identifier,
                name: name,
                provider: provider,
                enabled: line.trimmingCharacters(in: .whitespaces).hasPrefix("*"),
                state: state,
                interfaceName: preferredInterfaceName(in: statusOutput),
                isPrimaryInterface: booleanValue(for: "IsPrimaryInterface", in: statusOutput),
                includesAllNetworks: booleanValue(for: "TunnelIncludeAllNetworksKey", in: statusOutput)
                    ?? booleanValue(for: "IncludeAllNetworks", in: statusOutput),
                serverAddress: firstValue(for: "ServerAddress", in: statusOutput)
            )
        }
    }

    public static func parseRoute(destination: String, result: CommandResult) -> RouteObservation {
        let output = result.combinedOutput
        let lower = output.lowercased()
        let failureMarkers = ["not in table", "no route to host", "network is unreachable", "route: bad address"]
        if result.timedOut {
            return RouteObservation(destination: destination, interfaceName: nil, failure: "timeout")
        }
        if let marker = failureMarkers.first(where: { lower.contains($0) }) {
            return RouteObservation(destination: destination, interfaceName: nil, failure: marker)
        }
        let interface = firstValue(for: "interface", in: output)
        let gateway = firstValue(for: "gateway", in: output)
        if interface == nil {
            let reason = result.launchError ?? (result.terminationStatus == 0 ? "missing interface" : "exit \(result.terminationStatus ?? -1)")
            return RouteObservation(destination: destination, interfaceName: nil, gateway: gateway, failure: reason)
        }
        return RouteObservation(destination: destination, interfaceName: interface, gateway: gateway)
    }

    public static func parseDNSResolvers(_ output: String) -> [DNSResolver] {
        struct Builder {
            var index = 0
            var nameservers: [String] = []
            var interfaceName: String?
            var domain: String?
            var order: Int?
            var scoped = false
        }

        var result: [DNSResolver] = []
        var builder: Builder?
        var scopedSection = false

        func append(_ value: Builder?, to result: inout [DNSResolver]) {
            guard let value, !value.nameservers.isEmpty || value.interfaceName != nil else { return }
            result.append(DNSResolver(
                index: value.index,
                nameservers: value.nameservers,
                interfaceName: value.interfaceName,
                domain: value.domain,
                order: value.order,
                isScoped: value.scoped
            ))
        }

        for raw in output.split(whereSeparator: \Character.isNewline) {
            let line = String(raw).trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("DNS configuration") {
                append(builder, to: &result)
                builder = nil
                scopedSection = line.localizedCaseInsensitiveContains("scoped")
                continue
            }
            if line.hasPrefix("resolver #") {
                append(builder, to: &result)
                let index = Int(line.dropFirst("resolver #".count).trimmingCharacters(in: .whitespaces)) ?? 0
                builder = Builder(index: index, scoped: scopedSection)
                continue
            }
            guard builder != nil else { continue }
            if line.hasPrefix("nameserver[") {
                if let value = valueAfterColon(line) { builder?.nameservers.append(value) }
            } else if line.hasPrefix("if_index") {
                if let left = line.firstIndex(of: "("), let right = line[left...].firstIndex(of: ")") {
                    builder?.interfaceName = String(line[line.index(after: left)..<right])
                }
            } else if line.hasPrefix("domain") {
                builder?.domain = valueAfterColon(line)
            } else if line.hasPrefix("order") {
                builder?.order = valueAfterColon(line).flatMap(Int.init)
            }
        }
        append(builder, to: &result)
        return result
    }

    public static func parseSystemProxy(_ output: String) -> SystemProxySnapshot {
        let values = dictionaryValues(output)
        var entries: [SystemProxyEntry] = []
        if values["HTTPEnable"] == "1" {
            entries.append(SystemProxyEntry(kind: .http, host: values["HTTPProxy"], port: values["HTTPPort"].flatMap(Int.init)))
        }
        if values["HTTPSEnable"] == "1" {
            entries.append(SystemProxyEntry(kind: .https, host: values["HTTPSProxy"], port: values["HTTPSPort"].flatMap(Int.init)))
        }
        if values["SOCKSEnable"] == "1" {
            entries.append(SystemProxyEntry(kind: .socks, host: values["SOCKSProxy"], port: values["SOCKSPort"].flatMap(Int.init)))
        }
        if values["ProxyAutoConfigEnable"] == "1" {
            entries.append(SystemProxyEntry(kind: .pac, url: values["ProxyAutoConfigURLString"]))
        }
        if values["ProxyAutoDiscoveryEnable"] == "1" {
            entries.append(SystemProxyEntry(kind: .autoDiscovery))
        }
        return SystemProxySnapshot(activeEntries: entries)
    }

    public static func parseNetworkSetupServices(_ output: String) -> [NetworkServiceDescriptor] {
        output.split(whereSeparator: \Character.isNewline).compactMap { raw -> NetworkServiceDescriptor? in
            let line = String(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty,
                  !line.localizedCaseInsensitiveContains("denotes that a network service is disabled") else {
                return nil
            }
            let disabled = line.hasPrefix("*")
            let name = disabled
                ? String(line.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
                : line
            return name.isEmpty ? nil : NetworkServiceDescriptor(name: name, isDisabled: disabled)
        }
    }

    public static func parseProxyAssets(
        systemProxy: SystemProxySnapshot,
        residue: EnvironmentProxyResidue,
        servicesOutput: String,
        settings: [NetworkSetupProxyKey: CommandResult]
    ) -> [ProxyAsset] {
        var assets: [ProxyAsset] = systemProxy.activeEntries.map { entry in
            ProxyAsset(
                id: "system-\(entry.kind.rawValue)-\(proxyEndpoint(entry) ?? "active")",
                name: proxyKindLabel(entry.kind),
                kind: entry.kind,
                state: .active,
                source: "系统当前配置",
                endpoint: proxyEndpoint(entry)
            )
        }

        let services = Dictionary(uniqueKeysWithValues: parseNetworkSetupServices(servicesOutput).map { ($0.name, $0) })
        for (key, result) in settings where result.succeeded {
            let values = dictionaryValues(result.standardOutput)
            let enabled = values["Enabled"]?.lowercased() == "yes"
            let endpoint: String? = {
                if key.kind == .pac {
                    let value = values["URL"]?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let normalized = value?.lowercased()
                    return value?.isEmpty == false && normalized != "(null)" ? value : nil
                }
                guard let host = values["Server"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !host.isEmpty,
                      let port = values["Port"].flatMap(Int.init),
                      port > 0 else { return nil }
                return "\(host):\(port)"
            }()
            guard endpoint != nil || enabled else { continue }
            let serviceDisabled = services[key.service]?.isDisabled == true
            let matchesActive = systemProxy.activeEntries.contains { entry in
                entry.kind == key.kind && proxyEndpoint(entry) == endpoint
            }
            let state: ProxyAssetState
            if enabled && !serviceDisabled && matchesActive {
                continue
            } else if enabled && endpoint == nil {
                state = .uncertain
            } else {
                state = .dormant
            }
            assets.append(ProxyAsset(
                id: "networksetup-\(key.service)-\(key.kind.rawValue)",
                name: "\(key.service) · \(proxyKindLabel(key.kind))",
                kind: key.kind,
                state: state,
                source: "网络服务",
                endpoint: endpoint
            ))
        }

        for (scope, values) in [("进程环境", residue.process), ("launchctl", residue.launchd)] {
            for (key, value) in values.sorted(by: { $0.key < $1.key }) {
                let kind: SystemProxyKind = key.lowercased().contains("socks") || key.lowercased().contains("all_proxy")
                    ? .socks
                    : (key.lowercased().contains("https") ? .https : .http)
                assets.append(ProxyAsset(
                    id: "environment-\(scope)-\(key)",
                    name: key,
                    kind: kind,
                    state: .processScoped,
                    source: scope,
                    endpoint: value
                ))
            }
        }

        let priority: [ProxyAssetState: Int] = [
            .active: 0,
            .processScoped: 1,
            .dormant: 2,
            .uncertain: 3,
        ]
        return assets.sorted {
            let lhs = priority[$0.state] ?? 9
            let rhs = priority[$1.state] ?? 9
            return lhs == rhs ? $0.name < $1.name : lhs < rhs
        }
    }

    private static func proxyEndpoint(_ entry: SystemProxyEntry) -> String? {
        if let url = entry.url, !url.isEmpty { return url }
        guard let host = entry.host, !host.isEmpty, let port = entry.port else { return nil }
        return "\(host):\(port)"
    }

    private static func proxyKindLabel(_ kind: SystemProxyKind) -> String {
        switch kind {
        case .http: return "HTTP"
        case .https: return "HTTPS"
        case .socks: return "SOCKS"
        case .pac: return "PAC"
        case .autoDiscovery: return "自动发现"
        }
    }

    public static func parseLocalListeners(_ output: String) -> [LocalListener] {
        var processIdentifier: Int?
        var processName: String?
        var listeners: [LocalListener] = []
        var seen = Set<String>()

        for raw in output.split(whereSeparator: \Character.isNewline) {
            let line = String(raw)
            guard let marker = line.first else { continue }
            let value = String(line.dropFirst())
            switch marker {
            case "p":
                processIdentifier = Int(value)
                processName = nil
            case "c":
                processName = value
            case "n":
                guard let processIdentifier, let processName, !value.isEmpty else { continue }
                let key = "\(processIdentifier):\(value)"
                guard seen.insert(key).inserted else { continue }
                listeners.append(LocalListener(
                    processIdentifier: processIdentifier,
                    processName: processName,
                    endpoint: value,
                    exposure: listenerExposure(for: value)
                ))
            default:
                continue
            }
        }
        return listeners.sorted {
            if $0.processName != $1.processName { return $0.processName < $1.processName }
            return $0.endpoint < $1.endpoint
        }
    }

    public static func parseNetworkInformation(_ output: String) -> NetworkInformationSnapshot {
        struct Builder {
            let family: AddressFamily
            let name: String
            var address: String?
            var isReachable = false
            var hasReachabilityEvidence = false
            var isTransient = false
            var isVPN = false
        }

        var family: AddressFamily?
        var builder: Builder?
        var interfaces: [ReachabilityInterface] = []

        func append(_ builder: Builder?, to interfaces: inout [ReachabilityInterface]) {
            guard let builder else { return }
            interfaces.append(ReachabilityInterface(
                family: builder.family,
                name: builder.name,
                address: builder.address,
                isReachable: builder.isReachable,
                hasReachabilityEvidence: builder.hasReachabilityEvidence,
                isTransient: builder.isTransient,
                isVPN: builder.isVPN || isTunnelInterface(builder.name)
            ))
        }

        for raw in output.split(whereSeparator: \Character.isNewline) {
            let line = String(raw).trimmingCharacters(in: .whitespaces)
            if line == "IPv4 network interface information" {
                append(builder, to: &interfaces)
                builder = nil
                family = .ipv4
                continue
            }
            if line == "IPv6 network interface information" {
                append(builder, to: &interfaces)
                builder = nil
                family = .ipv6
                continue
            }
            if let family,
               let marker = line.range(of: " : flags"),
               !line.hasPrefix("REACH") {
                append(builder, to: &interfaces)
                let name = String(line[..<marker.lowerBound]).trimmingCharacters(in: .whitespaces)
                builder = name.isEmpty ? nil : Builder(family: family, name: name)
                continue
            }
            guard builder != nil else { continue }
            if line.hasPrefix("address") {
                builder?.address = valueAfterColon(line)
            } else if line.hasPrefix("VPN server") {
                builder?.isVPN = true
            } else if line.hasPrefix("reach") {
                builder?.hasReachabilityEvidence = true
                let flags = reachabilityFlagNames(in: line)
                builder?.isReachable = flags.contains("reachable")
                builder?.isTransient = flags.contains("transient connection")
            }
        }
        append(builder, to: &interfaces)
        return NetworkInformationSnapshot(
            ipv4: interfaces.filter { $0.family == .ipv4 },
            ipv6: interfaces.filter { $0.family == .ipv6 }
        )
    }

    private static func reachabilityFlagNames(in line: String) -> Set<String> {
        if let opening = line.firstIndex(of: "("),
           let closing = line[opening...].firstIndex(of: ")") {
            return Set(line[line.index(after: opening)..<closing]
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        }
        if let rawNames = valueAfterColon(line), rawNames.localizedCaseInsensitiveContains("reachable") {
            return Set(rawNames.split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        }
        guard let rawFlags = line.split(whereSeparator: \Character.isWhitespace)
            .first(where: { $0.lowercased().hasPrefix("0x") }),
              let value = UInt32(rawFlags.dropFirst(2), radix: 16) else { return [] }
        var names = Set<String>()
        if value & 0x2 != 0 { names.insert("reachable") }
        if value & 0x1 != 0 { names.insert("transient connection") }
        return names
    }

    public static func parseIPv6DefaultInterfaces(_ output: String) -> [String] {
        var seen = Set<String>()
        return output.split(whereSeparator: \Character.isNewline).compactMap { raw -> String? in
            let columns = raw.split(whereSeparator: \Character.isWhitespace)
            guard columns.first == "default", columns.count >= 4 else { return nil }
            let value = String(columns[3])
            return seen.insert(value).inserted ? value : nil
        }
    }

    private static func parseRoutes(_ values: [String: CommandResult]) -> [RouteObservation] {
        values.keys.sorted { lhs, rhs in
            if lhs == "default" { return true }
            if rhs == "default" { return false }
            return lhs < rhs
        }.map { parseRoute(destination: $0, result: values[$0]!) }
    }

    private static func selectPrimaryTunnel(from services: [TunnelService], routes: [RouteObservation]) -> TunnelService? {
        let connected = services.filter { $0.state == .connected }
        let routedInterfaces = Set(routes.compactMap(\.interfaceName))
        let flagged = connected.filter { $0.isPrimaryInterface == true }
        let flaggedMatches = flagged.filter { service in
            service.interfaceName.map(routedInterfaces.contains) ?? false
        }
        if flaggedMatches.count == 1 { return flaggedMatches[0] }
        if flagged.count == 1, routedInterfaces.isEmpty { return flagged[0] }
        if !flagged.isEmpty { return nil }
        let routeMatches = connected.filter { service in
            service.interfaceName.map(routedInterfaces.contains) ?? false
        }
        return routeMatches.count == 1 ? routeMatches[0] : nil
    }

    private static func enrichTunnelService(
        _ service: TunnelService,
        interfaces: [NetworkInterface]
    ) -> TunnelService {
        guard service.interfaceName == nil,
              isTailscaleService(service),
              let interfaceName = tailscaleInterface(in: interfaces) else {
            return service
        }
        return TunnelService(
            id: service.id,
            name: service.name,
            provider: service.provider,
            enabled: service.enabled,
            state: service.state,
            interfaceName: interfaceName,
            isPrimaryInterface: service.isPrimaryInterface,
            includesAllNetworks: service.includesAllNetworks,
            serverAddress: service.serverAddress
        )
    }

    private static func isTailscaleService(_ service: TunnelService) -> Bool {
        [service.name, service.provider]
            .compactMap { $0?.lowercased() }
            .contains { $0.contains("tailscale") }
    }

    private static func tailscaleInterface(in interfaces: [NetworkInterface]) -> String? {
        let candidates = interfaces.filter { interface in
            interface.isUp
                && interface.isRunning
                && interface.isPointToPoint
                && isTunnelInterface(interface.name)
                && interface.addresses.contains(where: isTailscaleIPv6Address)
        }
        guard candidates.count == 1 else { return nil }
        return candidates[0].name
    }

    private static func isTailscaleIPv6Address(_ raw: String) -> Bool {
        let address = raw.split(separator: "%", maxSplits: 1).first.map(String.init) ?? raw
        var ipv6 = in6_addr()
        guard address.withCString({ inet_pton(AF_INET6, $0, &ipv6) }) == 1 else { return false }
        let bytes = withUnsafeBytes(of: &ipv6) { Array($0) }
        return bytes.starts(with: [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0])
    }

    private static func assessPath(
        routes: [RouteObservation],
        auxiliaryInterfaces: [String] = [],
        primaryInterface: String?,
        familyAvailable: Bool,
        familyAvailabilityKnown: Bool = true
    ) -> NetworkPath {
        let interfaces = Array(Set(routes.compactMap(\.interfaceName))).sorted()
        guard !interfaces.isEmpty else {
            let auxiliary = Array(Set(auxiliaryInterfaces)).sorted()
            if let primaryInterface, auxiliary.contains(primaryInterface) {
                return .tunneled(interface: primaryInterface)
            }
            if auxiliary.count == 1, let interface = auxiliary.first {
                if isTunnelInterface(interface) { return .ambiguous(interfaces: [interface]) }
                return .physical(interface: interface)
            }
            if !auxiliary.isEmpty {
                return .ambiguous(interfaces: auxiliary)
            }
            guard familyAvailabilityKnown else { return .ambiguous(interfaces: []) }
            return familyAvailable ? .ambiguous(interfaces: []) : .unavailable
        }
        guard interfaces.count == 1, let interface = interfaces.first else {
            return .ambiguous(interfaces: interfaces)
        }
        if interface == primaryInterface { return .tunneled(interface: interface) }
        if isTunnelInterface(interface) { return .ambiguous(interfaces: interfaces) }
        return .physical(interface: interface)
    }

    private static func assessIPv6Path(
        routes: [RouteObservation],
        auxiliaryInterfaces: [String],
        primaryInterface: String?,
        familyAvailable: Bool,
        familyAvailabilityKnown: Bool
    ) -> NetworkPath {
        if routes.contains(where: { $0.interfaceName != nil }) {
            return assessPath(
                routes: routes,
                primaryInterface: primaryInterface,
                familyAvailable: familyAvailable,
                familyAvailabilityKnown: familyAvailabilityKnown
            )
        }
        if hasConfirmedNoRoute(routes) {
            return .unavailable
        }

        let auxiliary = Array(Set(auxiliaryInterfaces)).sorted()
        if !auxiliary.isEmpty {
            return .ambiguous(interfaces: auxiliary)
        }
        guard familyAvailabilityKnown else { return .ambiguous(interfaces: []) }
        return familyAvailable ? .ambiguous(interfaces: []) : .unavailable
    }

    private static func hasConfirmedNoRoute(_ routes: [RouteObservation]) -> Bool {
        let definitiveFailures = Set([
            "not in table",
            "no route to host",
            "network is unreachable",
        ])
        return !routes.isEmpty && routes.allSatisfy { route in
            route.interfaceName == nil
                && route.failure.map(definitiveFailures.contains) == true
        }
    }

    private static func ipv6EvidenceSources(
        source: String?,
        hasConfirmedNoRoute: Bool
    ) -> [String] {
        var sources: [String] = []
        if hasConfirmedNoRoute {
            sources.append("公网路由查询均无可用路由")
        }
        if let source {
            sources.append(source == "scutil --nwi" ? "scutil --nwi（接口辅助）" : source)
        }
        return sources
    }

    private static func assessDNSPath(_ resolvers: [DNSResolver], primaryInterface: String?) -> NetworkPath {
        let candidates = resolvers.filter { $0.domain == nil && !$0.nameservers.isEmpty }
        guard let preferred = (candidates.isEmpty ? resolvers : candidates).min(by: { $0.index < $1.index }) else {
            return .unavailable
        }
        guard let interface = preferred.interfaceName else { return .ambiguous(interfaces: []) }
        if interface == primaryInterface { return .tunneled(interface: interface) }
        if isTunnelInterface(interface) { return .ambiguous(interfaces: [interface]) }
        return .physical(interface: interface)
    }

    private static func collectIssues(_ evidence: NetworkRawEvidence) -> [DiagnosticIssue] {
        var issues: [DiagnosticIssue] = []
        let commands: [(String, CommandResult, DiagnosticSeverity)] = [
            ("network-services", evidence.networkServices, .error),
            ("dns", evidence.dns, .error),
            ("system-proxy", evidence.systemProxy, .warning),
            ("networksetup-services", evidence.networkSetupServices, .info),
            ("network-information", evidence.networkInformation, .info),
            ("ipv6-route-table", evidence.ipv6RouteTable, .info),
            ("listening-sockets", evidence.listeningSockets, .info),
        ]
        for (source, result, severity) in commands where !result.succeeded {
            let message = result.timedOut ? "command timed out" : (result.launchError ?? "command exited with \(result.terminationStatus ?? -1)")
            issues.append(DiagnosticIssue(source: source, message: message, severity: severity))
        }
        let serviceOutput = evidence.networkServices.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        if evidence.networkServices.succeeded,
           !serviceOutput.isEmpty,
           !serviceOutput.localizedCaseInsensitiveContains("network connection services") {
            issues.append(DiagnosticIssue(
                source: "network-services",
                message: "unrecognized command output",
                severity: .error
            ))
        }
        if evidence.dns.succeeded,
           parseDNSResolvers(evidence.dns.standardOutput).isEmpty,
           !evidence.dns.standardOutput.localizedCaseInsensitiveContains("no dns configuration") {
            issues.append(DiagnosticIssue(
                source: "dns",
                message: "resolver evidence unavailable",
                severity: .error
            ))
        }
        for (identifier, result) in evidence.tunnelStatuses where !result.succeeded {
            let message = result.timedOut ? "command timed out" : (result.launchError ?? "command exited with \(result.terminationStatus ?? -1)")
            issues.append(DiagnosticIssue(source: "tunnel-status-\(identifier)", message: message, severity: .warning))
        }
        for (destination, result) in evidence.ipv4Routes where parseRoute(destination: destination, result: result).failure != nil {
            issues.append(DiagnosticIssue(source: "ipv4-route-\(destination)", message: "route evidence unavailable", severity: .warning))
        }
        for (destination, result) in evidence.ipv6Routes where parseRoute(destination: destination, result: result).failure != nil {
            issues.append(DiagnosticIssue(source: "ipv6-route-\(destination)", message: "route evidence unavailable", severity: .info))
        }
        return issues
    }

    private static func connectionState(_ raw: String) -> ConnectionState {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "connected": return .connected
        case "connecting": return .connecting
        case "disconnected": return .disconnected
        default: return .unknown
        }
    }

    private static func firstValue(for key: String, in output: String) -> String? {
        values(for: key, in: output).first
    }

    private static func values(for key: String, in output: String) -> [String] {
        var values: [String] = []
        for raw in output.split(whereSeparator: \Character.isNewline) {
            let line = String(raw).trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix(key), let value = valueAfterColon(line), !value.isEmpty else { continue }
            values.append(value.trimmingCharacters(in: CharacterSet(charactersIn: "\"")))
        }
        return values
    }

    private static func preferredInterfaceName(in output: String) -> String? {
        let candidates = values(for: "InterfaceName", in: output)
        return candidates.first(where: isTunnelInterface) ?? candidates.last
    }

    private static func booleanValue(for key: String, in output: String) -> Bool? {
        guard let value = firstValue(for: key, in: output) else { return nil }
        if ["1", "true", "yes"].contains(value.lowercased()) { return true }
        if ["0", "false", "no"].contains(value.lowercased()) { return false }
        return nil
    }

    private static func valueAfterColon(_ line: String) -> String? {
        guard let colon = line.firstIndex(of: ":") else { return nil }
        return String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
    }

    private static func dictionaryValues(_ output: String) -> [String: String] {
        var values: [String: String] = [:]
        for raw in output.split(whereSeparator: \Character.isNewline) {
            let line = String(raw).trimmingCharacters(in: .whitespaces)
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: colon)...])
                .trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            values[key] = value
        }
        return values
    }

    private static func proxyVariables(in environment: [String: String]) -> [String: String] {
        let supported = Set(["http_proxy", "https_proxy", "all_proxy", "ftp_proxy"])
        return environment.filter { supported.contains($0.key.lowercased()) && !$0.value.isEmpty }
    }

    private static func hasUsableIPv6(_ interfaces: [NetworkInterface]) -> Bool {
        interfaces.contains { interface in
            interface.isUp && interface.addresses.contains { address in
                address.contains(":") && address != "::1" && !address.lowercased().hasPrefix("fe80:")
            }
        }
    }

    private static func isTunnelInterface(_ name: String) -> Bool {
        name.lowercased().hasPrefix("utun") || name.lowercased().hasPrefix("ppp") || name.lowercased().hasPrefix("ipsec")
    }

    private static func isBenchmarkAddress(_ raw: String) -> Bool {
        let parts = raw.split(separator: ".").compactMap { UInt8($0) }
        guard parts.count == 4 else { return false }
        return parts[0] == 198 && (parts[1] == 18 || parts[1] == 19)
    }

    private static func listenerExposure(for endpoint: String) -> ListenerExposure {
        let normalized = endpoint.lowercased()
        if normalized.hasPrefix("127.")
            || normalized.hasPrefix("[::1]:")
            || normalized.hasPrefix("localhost:") {
            return .loopback
        }
        if normalized.hasPrefix("*:")
            || normalized.hasPrefix("0.0.0.0:")
            || normalized.hasPrefix("[::]:") {
            return .allInterfaces
        }
        return normalized.contains(":") ? .localNetwork : .unknown
    }
}

// MARK: - Pure assessment

public enum CaptureMode: String, Equatable, Sendable {
    case fullTunnel
    case systemProxy
    case direct
    case indeterminate
}

public enum OverviewStatus: String, Equatable, Sendable {
    case healthy
    case attention
    case offline
    case insufficientEvidence
}

public enum StatusRowSeverity: String, Equatable, Sendable {
    case normal
    case attention
    case unavailable
}

public struct NetworkStatusRow: Identifiable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let value: String
    public let detail: String?
    public let severity: StatusRowSeverity

    public init(id: String, label: String, value: String, detail: String? = nil, severity: StatusRowSeverity) {
        self.id = id
        self.label = label
        self.value = value
        self.detail = detail
        self.severity = severity
    }
}

public struct NetworkAssessment: Equatable, Sendable {
    public let captureMode: CaptureMode
    public let overview: OverviewStatus
    public let title: String
    public let detail: String
    public let statusRows: [NetworkStatusRow]

    public init(
        captureMode: CaptureMode,
        overview: OverviewStatus,
        title: String,
        detail: String,
        statusRows: [NetworkStatusRow]
    ) {
        self.captureMode = captureMode
        self.overview = overview
        self.title = title
        self.detail = detail
        self.statusRows = statusRows
    }

    public static func evaluate(_ snapshot: NetworkSnapshot) -> NetworkAssessment {
        let captureMode: CaptureMode
        if snapshot.primaryTunnel != nil, case .tunneled = snapshot.ipv4.path {
            captureMode = .fullTunnel
        } else if snapshot.primaryTunnel == nil, snapshot.systemProxy.isActive {
            captureMode = .systemProxy
        } else if snapshot.primaryTunnel == nil, case .physical = snapshot.ipv4.path {
            captureMode = .direct
        } else {
            captureMode = .indeterminate
        }

        let ipv4Concern: Bool = {
            if case .tunneled = snapshot.ipv4.path { return false }
            return true
        }()
        let ipv6Concern: Bool = {
            switch snapshot.ipv6.path {
            case .physical, .ambiguous: return true
            case .tunneled, .unavailable: return false
            }
        }()
        let dnsConcern: Bool = {
            if case .tunneled = snapshot.dns.path { return false }
            return true
        }()
        let pathConcern = ipv4Concern || ipv6Concern || dnsConcern
        let pathEvidenceUnknown: Bool = {
            [snapshot.ipv4.path, snapshot.ipv6.path, snapshot.dns.path].contains { path in
                guard case .ambiguous(let interfaces) = path else { return false }
                return interfaces.isEmpty
            }
        }()
        let residueConcern = snapshot.systemProxy.isActive || snapshot.envResidue.state != .clean
        let criticalError = snapshot.errors.contains { $0.severity == .error }

        let overview: OverviewStatus
        if criticalError || captureMode == .indeterminate || pathEvidenceUnknown {
            overview = .insufficientEvidence
        } else if captureMode == .fullTunnel && !pathConcern && !residueConcern {
            overview = .healthy
        } else {
            overview = .attention
        }

        let title: String
        switch (captureMode, overview) {
        case (.fullTunnel, .healthy): title = "全量 TUN 正常"
        case (.fullTunnel, .insufficientEvidence): title = "全量 TUN 证据待补"
        case (.fullTunnel, _): title = "全量 TUN 需要关注"
        case (.systemProxy, _): title = "系统代理模式"
        case (.direct, _): title = "物理网络直连"
        case (.indeterminate, _): title = "网络证据不足"
        }
        let tunnelDetail = snapshot.primaryTunnel.map { tunnel in
            [tunnel.name, tunnel.interfaceName].compactMap { $0 }.joined(separator: " · ")
        } ?? "主 TUN 待确认"

        var rows = [
            NetworkStatusRow(
                id: "primary-tunnel",
                label: "主 TUN",
                value: tunnelDetail,
                detail: snapshot.secondaryTunnels.isEmpty ? nil : "辅助 TUN：\(snapshot.secondaryTunnels.map(\.name).joined(separator: "、"))",
                severity: snapshot.primaryTunnel == nil ? .attention : .normal
            ),
            pathRow(
                id: "ipv4",
                label: "IPv4 路径",
                path: snapshot.ipv4.path,
                evidenceSources: snapshot.ipv4.evidenceSources
            ),
            pathRow(
                id: "ipv6",
                label: "IPv6 路径",
                path: snapshot.ipv6.path,
                evidenceSources: snapshot.ipv6.evidenceSources
            ),
            pathRow(
                id: "dns",
                label: "DNS 路径",
                path: snapshot.dns.path,
                suffix: snapshot.dns.usesFakeIPRange ? " · Fake-IP" : "",
                evidenceSources: ["scutil --dns"]
            ),
        ]
        rows.append(NetworkStatusRow(
            id: "system-proxy",
            label: "系统代理",
            value: snapshot.systemProxy.isActive ? "已启用" : "整洁",
            severity: snapshot.systemProxy.isActive ? .attention : .normal
        ))
        rows.append(NetworkStatusRow(
            id: "environment",
            label: "环境代理",
            value: snapshot.envResidue.state == .clean ? "整洁" : "存在作用域配置",
            severity: snapshot.envResidue.state == .clean ? .normal : .attention
        ))

        return NetworkAssessment(
            captureMode: captureMode,
            overview: overview,
            title: title,
            detail: tunnelDetail,
            statusRows: rows
        )
    }

    private static func pathRow(
        id: String,
        label: String,
        path: NetworkPath,
        suffix: String = "",
        evidenceSources: [String] = []
    ) -> NetworkStatusRow {
        let evidence = evidenceSources.isEmpty ? nil : evidenceSources.joined(separator: " · ")
        switch path {
        case .tunneled(let interface):
            return NetworkStatusRow(id: id, label: label, value: "经 \(interface)\(suffix)", detail: evidence, severity: .normal)
        case .physical(let interface):
            let detail = ["物理接口", evidence].compactMap { $0 }.joined(separator: " · ")
            return NetworkStatusRow(id: id, label: label, value: "经 \(interface)\(suffix)", detail: detail, severity: .attention)
        case .unavailable:
            return NetworkStatusRow(id: id, label: label, value: "不可用\(suffix)", detail: evidence, severity: .unavailable)
        case .ambiguous(let interfaces):
            if id == "ipv6" {
                let interfaceEvidence = interfaces.isEmpty
                    ? nil
                    : "NWI 接口：\(interfaces.joined(separator: " / "))"
                let detail = [interfaceEvidence, evidence].compactMap { $0 }.joined(separator: " · ")
                return NetworkStatusRow(
                    id: id,
                    label: label,
                    value: "证据不足\(suffix)",
                    detail: detail.isEmpty ? nil : detail,
                    severity: .attention
                )
            }
            let value = interfaces.isEmpty ? "证据不足" : interfaces.joined(separator: " / ")
            return NetworkStatusRow(id: id, label: label, value: "\(value)\(suffix)", detail: evidence, severity: .attention)
        }
    }
}

// MARK: - Probe classification

public enum ProbeOutcome: Equatable, Sendable {
    case success(status: Int)
    case redirected(status: Int, location: String?)
    case regionRestricted(status: Int, location: String?)
    case authenticationRequired(status: Int)
    case accessRestricted(status: Int)
    case endpointMismatch(status: Int)
    case rateLimited(status: Int)
    case upstreamError(status: Int)
    case clientError(status: Int)
    case unexpectedHTTPStatus(Int)
    case dnsFailure
    case timeout
    case connectionRefused
    case tlsFailure
    case connectionLost
    case offline
    case cancelled
    case transportFailure(code: Int)

    public var pathReachable: Bool {
        switch self {
        case .success, .redirected, .regionRestricted, .authenticationRequired,
             .accessRestricted, .endpointMismatch, .rateLimited, .upstreamError,
             .clientError, .unexpectedHTTPStatus:
            return true
        default:
            return false
        }
    }

    public var requiresAttention: Bool {
        switch self {
        case .success, .redirected, .authenticationRequired, .endpointMismatch:
            return false
        default:
            return true
        }
    }
}

public enum ProbeClassifier {
    public static func classify(statusCode: Int, location: String? = nil) -> ProbeOutcome {
        switch statusCode {
        case 200...299:
            return .success(status: statusCode)
        case 300...399:
            if isRegionRestriction(location) {
                return .regionRestricted(status: statusCode, location: location)
            }
            return .redirected(status: statusCode, location: location)
        case 401:
            return .authenticationRequired(status: statusCode)
        case 403:
            return .accessRestricted(status: statusCode)
        case 404, 405:
            return .endpointMismatch(status: statusCode)
        case 429:
            return .rateLimited(status: statusCode)
        case 500...599:
            return .upstreamError(status: statusCode)
        case 400...499:
            return .clientError(status: statusCode)
        default:
            return .unexpectedHTTPStatus(statusCode)
        }
    }

    public static func classify(urlError: URLError) -> ProbeOutcome {
        switch urlError.code {
        case .cannotFindHost, .dnsLookupFailed:
            return .dnsFailure
        case .timedOut:
            return .timeout
        case .cannotConnectToHost:
            return .connectionRefused
        case .secureConnectionFailed, .serverCertificateHasBadDate,
             .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
             .serverCertificateNotYetValid, .clientCertificateRejected,
             .clientCertificateRequired:
            return .tlsFailure
        case .networkConnectionLost:
            return .connectionLost
        case .notConnectedToInternet, .internationalRoamingOff,
             .callIsActive, .dataNotAllowed:
            return .offline
        case .cancelled:
            return .cancelled
        default:
            return .transportFailure(code: urlError.errorCode)
        }
    }

    private static func isRegionRestriction(_ location: String?) -> Bool {
        guard let value = location?.lowercased() else { return false }
        return ["unavailable-in-region", "unsupported-country", "country-not-supported"]
            .contains(where: value.contains)
    }
}

// MARK: - Refresh generation isolation

public actor RefreshGenerationGate {
    public struct Token: Hashable, Sendable {
        fileprivate let value: UInt64
    }

    private var generation: UInt64 = 0

    public init() {}

    public func begin() -> Token {
        generation &+= 1
        return Token(value: generation)
    }

    public func isCurrent(_ token: Token) -> Bool {
        token.value == generation
    }

    public func accept<Value: Sendable>(_ value: Value, for token: Token) -> Value? {
        isCurrent(token) ? value : nil
    }

    public func invalidate() {
        generation &+= 1
    }
}

// MARK: - Runtime detector

public struct NetworkDetector: Sendable {
    private let runner: any CommandRunning
    private let processEnvironment: [String: String]
    private let interfaceProvider: @Sendable () -> [NetworkInterface]

    public init(
        runner: any CommandRunning = SystemCommandRunner(),
        processEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        interfaceProvider: @escaping @Sendable () -> [NetworkInterface] = { InterfaceInventory.capture() }
    ) {
        self.runner = runner
        self.processEnvironment = processEnvironment
        self.interfaceProvider = interfaceProvider
    }

    public func capture() async -> NetworkSnapshot {
        async let networkServicesTask = runner.run(command(.scutil, ["--nc", "list"]))
        async let networkSetupServicesTask = runner.run(command(.networksetup, ["-listallnetworkservices"]))
        let (networkServices, networkSetupServices) = await (networkServicesTask, networkSetupServicesTask)
        let stubs = NetworkSnapshotParser.parseTunnelServices(list: networkServices.standardOutput)
        let setupServices = NetworkSnapshotParser.parseNetworkSetupServices(networkSetupServices.standardOutput)

        enum Key: Hashable {
            case status(String)
            case ipv4(String)
            case ipv6(String)
            case dns
            case proxy
            case nwi
            case ipv6RouteTable
            case listeners
            case launchd(String)
            case networkSetup(NetworkSetupProxyKey)
        }

        let ipv4Destinations = ["default", "1.1.1.1", "8.8.8.8"]
        let ipv6Destinations = ["default", "2606:4700:4700::1111", "2001:4860:4860::8888"]
        let proxyVariables = [
            "http_proxy", "https_proxy", "all_proxy", "ftp_proxy",
            "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "FTP_PROXY",
        ]
        var requests: [(Key, CommandRequest)] = [
            (.dns, command(.scutil, ["--dns"])),
            (.proxy, command(.scutil, ["--proxy"])),
            (.nwi, command(.scutil, ["--nwi"])),
            (.ipv6RouteTable, command(.netstat, ["-rn", "-f", "inet6"])),
            (.listeners, command(.lsof, ["-nP", "-iTCP", "-sTCP:LISTEN", "-Fpcn"])),
        ]
        requests += stubs.map { (.status($0.id), command(.scutil, ["--nc", "status", $0.id])) }
        requests += ipv4Destinations.map { destination in
            (.ipv4(destination), command(.route, ["-n", "get", destination]))
        }
        requests += ipv6Destinations.map { destination in
            (.ipv6(destination), command(.route, ["-n", "get", "-inet6", destination]))
        }
        requests += proxyVariables.map { variable in
            (.launchd(variable), command(.launchctl, ["getenv", variable]))
        }
        let networkSetupArguments: [(SystemProxyKind, String)] = [
            (.http, "-getwebproxy"),
            (.https, "-getsecurewebproxy"),
            (.socks, "-getsocksfirewallproxy"),
            (.pac, "-getautoproxyurl"),
            (.autoDiscovery, "-getproxyautodiscovery"),
        ]
        for service in setupServices {
            for (kind, option) in networkSetupArguments {
                let key = NetworkSetupProxyKey(service: service.name, kind: kind)
                requests.append((.networkSetup(key), command(.networksetup, [option, service.name])))
            }
        }

        var results: [Key: CommandResult] = [:]
        let batchSize = 4
        var batchStart = requests.startIndex
        while batchStart < requests.endIndex {
            let batchEnd = requests.index(batchStart, offsetBy: batchSize, limitedBy: requests.endIndex)
                ?? requests.endIndex
            let batch = requests[batchStart..<batchEnd]
            await withTaskGroup(of: (Key, CommandResult).self) { group in
                for (key, request) in batch {
                    group.addTask { (key, await runner.run(request)) }
                }
                for await (key, result) in group {
                    results[key] = result
                }
            }
            batchStart = batchEnd
        }

        let evidence = NetworkRawEvidence(
            networkServices: networkServices,
            tunnelStatuses: Dictionary(uniqueKeysWithValues: stubs.map { ($0.id, results[.status($0.id)] ?? CommandResult(terminationStatus: nil, launchError: "missing result")) }),
            ipv4Routes: Dictionary(uniqueKeysWithValues: ipv4Destinations.map { ($0, results[.ipv4($0)] ?? CommandResult(terminationStatus: nil, launchError: "missing result")) }),
            ipv6Routes: Dictionary(uniqueKeysWithValues: ipv6Destinations.map { ($0, results[.ipv6($0)] ?? CommandResult(terminationStatus: nil, launchError: "missing result")) }),
            dns: results[.dns] ?? CommandResult(terminationStatus: nil, launchError: "missing result"),
            systemProxy: results[.proxy] ?? CommandResult(terminationStatus: nil, launchError: "missing result"),
            networkSetupServices: networkSetupServices,
            networkSetupProxySettings: Dictionary(uniqueKeysWithValues: setupServices.flatMap { service in
                networkSetupArguments.map { kind, _ in
                    let key = NetworkSetupProxyKey(service: service.name, kind: kind)
                    return (key, results[.networkSetup(key)] ?? CommandResult(terminationStatus: nil, launchError: "missing result"))
                }
            }),
            networkInformation: results[.nwi] ?? CommandResult(terminationStatus: nil, launchError: "missing result"),
            ipv6RouteTable: results[.ipv6RouteTable] ?? CommandResult(terminationStatus: nil, launchError: "missing result"),
            listeningSockets: results[.listeners] ?? CommandResult(terminationStatus: nil, launchError: "missing result"),
            launchdEnvironment: Dictionary(uniqueKeysWithValues: proxyVariables.map { ($0, results[.launchd($0)] ?? CommandResult()) }),
            processEnvironment: processEnvironment,
            interfaces: interfaceProvider()
        )
        return NetworkSnapshotParser.parse(evidence)
    }

    private enum Executable {
        case scutil
        case route
        case launchctl
        case netstat
        case lsof
        case networksetup

        var url: URL {
            switch self {
            case .scutil: return URL(fileURLWithPath: "/usr/sbin/scutil")
            case .route: return URL(fileURLWithPath: "/sbin/route")
            case .launchctl: return URL(fileURLWithPath: "/bin/launchctl")
            case .netstat: return URL(fileURLWithPath: "/usr/sbin/netstat")
            case .lsof: return URL(fileURLWithPath: "/usr/sbin/lsof")
            case .networksetup: return URL(fileURLWithPath: "/usr/sbin/networksetup")
            }
        }
    }

    private func command(_ executable: Executable, _ arguments: [String]) -> CommandRequest {
        CommandRequest(executableURL: executable.url, arguments: arguments, timeout: 2)
    }
}

public enum InterfaceInventory {
    public static func capture() -> [NetworkInterface] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let start = first else { return [] }
        defer { freeifaddrs(first) }

        struct Builder {
            var isUp = false
            var isRunning = false
            var isPointToPoint = false
            var isLoopback = false
            var addresses = Set<String>()
        }
        var builders: [String: Builder] = [:]
        var cursor: UnsafeMutablePointer<ifaddrs>? = start
        while let current = cursor {
            let value = current.pointee
            let name = String(cString: value.ifa_name)
            var builder = builders[name] ?? Builder()
            let flags = Int32(value.ifa_flags)
            builder.isUp = builder.isUp || (flags & IFF_UP) != 0
            builder.isRunning = builder.isRunning || (flags & IFF_RUNNING) != 0
            builder.isPointToPoint = builder.isPointToPoint || (flags & IFF_POINTOPOINT) != 0
            builder.isLoopback = builder.isLoopback || (flags & IFF_LOOPBACK) != 0
            if let address = value.ifa_addr,
               address.pointee.sa_family == UInt8(AF_INET) || address.pointee.sa_family == UInt8(AF_INET6) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let status = getnameinfo(
                    address,
                    socklen_t(address.pointee.sa_len),
                    &host,
                    socklen_t(host.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                )
                if status == 0 {
                    let bytes = host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
                    let addressText = String(decoding: bytes, as: UTF8.self)
                    builder.addresses.insert(addressText)
                }
            }
            builders[name] = builder
            cursor = value.ifa_next
        }
        return builders.map { name, value in
            NetworkInterface(
                name: name,
                isUp: value.isUp,
                isRunning: value.isRunning,
                isPointToPoint: value.isPointToPoint,
                isLoopback: value.isLoopback,
                addresses: value.addresses.sorted()
            )
        }.sorted { $0.name < $1.name }
    }
}
