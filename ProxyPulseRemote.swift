import Foundation
import Darwin

// MARK: - Explicit remote diagnostics

public enum DiagnosticsExplanationPreference {
    public static let key = "proxyPulse.diagnosticsExplanationHidden"

    public static func isHidden(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: key)
    }

    public static func setHidden(
        _ hidden: Bool,
        in defaults: UserDefaults = .standard
    ) {
        defaults.set(hidden, forKey: key)
    }
}

public enum ExpectedEgressPreference {
    public static let key = "proxyPulse.expectedEgressIP"

    public static func parse(_ raw: String) -> [String] {
        let separators = CharacterSet(charactersIn: ",;，；\n\t ")
        var seen = Set<String>()
        return raw.components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    public static func load(
        from defaults: UserDefaults = .standard
    ) -> [String] {
        if let addresses = defaults.stringArray(forKey: key) {
            return parse(addresses.joined(separator: ","))
        }
        guard let legacyValue = defaults.string(forKey: key) else { return [] }
        return parse(legacyValue)
    }

    @discardableResult
    public static func save(
        _ raw: String,
        to defaults: UserDefaults = .standard
    ) -> [String] {
        let addresses = parse(raw)
        if addresses.isEmpty {
            defaults.removeObject(forKey: key)
        } else {
            defaults.set(addresses, forKey: key)
        }
        defaults.synchronize()
        return load(from: defaults)
    }

    public static func validateAndSave(
        _ raw: String,
        to defaults: UserDefaults = .standard
    ) -> ExpectedEgressSaveResult {
        let tokens = parse(raw)
        let invalidTokens = tokens.filter {
            RemoteDiagnosticsService.publicAddressFamily(of: $0) == nil
        }
        guard invalidTokens.isEmpty else {
            return ExpectedEgressSaveResult(
                savedIPs: load(from: defaults),
                invalidTokens: invalidTokens
            )
        }
        return ExpectedEgressSaveResult(
            savedIPs: save(raw, to: defaults),
            invalidTokens: []
        )
    }

    public static func canonicalPublicIP(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let family = RemoteDiagnosticsService.publicAddressFamily(of: trimmed) else {
            return nil
        }
        switch family {
        case .ipv4:
            var addr = in_addr()
            guard trimmed.withCString({ inet_pton(AF_INET, $0, &addr) }) == 1 else { return nil }
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else { return nil }
            return String(cString: buf)
        case .ipv6:
            var addr = in6_addr()
            guard trimmed.withCString({ inet_pton(AF_INET6, $0, &addr) }) == 1 else { return nil }
            var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_ntop(AF_INET6, &addr, &buf, socklen_t(INET6_ADDRSTRLEN)) != nil else { return nil }
            return String(cString: buf)
        }
    }

    public static func evaluateAllowedEgress(
        allowedIPs: [String],
        families: [EgressFamilySnapshot]
    ) -> AllowedEgressMatch {
        guard !allowedIPs.isEmpty else {
            return AllowedEgressMatch(isSatisfied: true, mismatchedIPs: [], checkedFamilies: [])
        }
        let allowedSet = Set(allowedIPs.map { canonicalPublicIP($0) ?? $0 })
        let configuredFamilies = Set(allowedIPs.compactMap {
            RemoteDiagnosticsService.publicAddressFamily(of: $0)
        })
        let scopedObserved = families
            .filter { configuredFamilies.contains($0.family) }
            .flatMap { family in family.observations.compactMap(\.ip) }
        let mismatchedIPs = Array(Set(scopedObserved.filter { observed in
            let normalized = canonicalPublicIP(observed) ?? observed
            return !allowedSet.contains(normalized)
        })).sorted()
        let hasAllowedMatch = scopedObserved.contains { observed in
            let normalized = canonicalPublicIP(observed) ?? observed
            return allowedSet.contains(normalized)
        }
        return AllowedEgressMatch(
            isSatisfied: mismatchedIPs.isEmpty && hasAllowedMatch,
            mismatchedIPs: mismatchedIPs,
            checkedFamilies: configuredFamilies
        )
    }
}

public struct ExpectedEgressSaveResult: Equatable, Sendable {
    public let savedIPs: [String]
    public let invalidTokens: [String]

    public init(savedIPs: [String], invalidTokens: [String]) {
        self.savedIPs = savedIPs
        self.invalidTokens = invalidTokens
    }

    public var succeeded: Bool { invalidTokens.isEmpty }

    public var message: String {
        guard invalidTokens.isEmpty else {
            return "包含无效公网 IP：\(invalidTokens.joined(separator: ", "))"
        }
        return savedIPs.isEmpty
            ? "已清除允许出口 IP，正在重新校验"
            : "已保存 \(savedIPs.count) 个允许 IP，正在重新校验"
    }
}

public struct AllowedEgressMatch: Equatable, Sendable {
    public let isSatisfied: Bool
    public let mismatchedIPs: [String]
    public let checkedFamilies: Set<AddressFamily>

    public init(
        isSatisfied: Bool,
        mismatchedIPs: [String],
        checkedFamilies: Set<AddressFamily> = []
    ) {
        self.isSatisfied = isSatisfied
        self.mismatchedIPs = mismatchedIPs
        self.checkedFamilies = checkedFamilies
    }
}

public struct IPGeo: Codable, Equatable, Sendable {
    public let ip: String?
    public let city: String?
    public let region: String?
    public let country_name: String?
    public let org: String?
    public let timezone: String?

    public init(
        ip: String?,
        city: String? = nil,
        region: String? = nil,
        country_name: String? = nil,
        org: String? = nil,
        timezone: String? = nil
    ) {
        self.ip = ip
        self.city = city
        self.region = region
        self.country_name = country_name
        self.org = org
        self.timezone = timezone
    }
}

public struct EgressSourceObservation: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let requestedFamily: AddressFamily?
    public let ip: String?
    public let remoteAddress: String?
    public let error: String?

    public init(
        id: String,
        name: String,
        requestedFamily: AddressFamily? = nil,
        ip: String?,
        remoteAddress: String? = nil,
        error: String? = nil
    ) {
        self.id = id
        self.name = name
        self.requestedFamily = requestedFamily
        self.ip = ip
        self.remoteAddress = remoteAddress
        self.error = error
    }
}

public enum EgressVerificationState: String, Equatable, Sendable {
    case verified
    case partial
    case inconsistent
    case unavailable
}

public struct EgressFamilySnapshot: Identifiable, Equatable, Sendable {
    public var id: String { family.rawValue }
    public let family: AddressFamily
    public let observations: [EgressSourceObservation]
    public let consensusIP: String?
    public let state: EgressVerificationState

    public init(
        family: AddressFamily,
        observations: [EgressSourceObservation],
        consensusIP: String?,
        state: EgressVerificationState
    ) {
        self.family = family
        self.observations = observations
        self.consensusIP = consensusIP
        self.state = state
    }
}

public struct EgressSnapshot: Equatable, Sendable {
    public let capturedAt: Date
    public let observations: [EgressSourceObservation]
    public let consensusIP: String?
    public let isConsistent: Bool
    public let geo: IPGeo?
    public let ipv4: EgressFamilySnapshot
    public let ipv6: EgressFamilySnapshot

    public init(
        capturedAt: Date,
        observations: [EgressSourceObservation],
        consensusIP: String?,
        isConsistent: Bool,
        geo: IPGeo?,
        ipv4: EgressFamilySnapshot? = nil,
        ipv6: EgressFamilySnapshot? = nil
    ) {
        self.capturedAt = capturedAt
        self.observations = observations
        self.consensusIP = consensusIP
        self.isConsistent = isConsistent
        self.geo = geo
        self.ipv4 = ipv4 ?? Self.makeFamilySnapshot(.ipv4, observations: observations)
        self.ipv6 = ipv6 ?? Self.makeFamilySnapshot(.ipv6, observations: observations)
    }

    static func makeFamilySnapshot(
        _ family: AddressFamily,
        observations: [EgressSourceObservation]
    ) -> EgressFamilySnapshot {
        let scoped = observations.filter { observation in
            if let requested = observation.requestedFamily { return requested == family }
            guard let ip = observation.ip else { return false }
            return RemoteDiagnosticsService.addressFamily(of: ip) == family
        }
        let valid = scoped.compactMap(\.ip).filter {
            RemoteDiagnosticsService.addressFamily(of: $0) == family
        }
        let unique = Set(valid)
        let state: EgressVerificationState
        if unique.count > 1 {
            state = .inconsistent
        } else if valid.count >= 2, unique.count == 1 {
            state = .verified
        } else if unique.count == 1 {
            state = .partial
        } else {
            state = .unavailable
        }
        return EgressFamilySnapshot(
            family: family,
            observations: scoped,
            consensusIP: unique.count == 1 ? unique.first : nil,
            state: state
        )
    }

    public static func inconsistencyDetail(
        families: [EgressFamilySnapshot]
    ) -> String? {
        let inconsistent = families.filter { $0.state == .inconsistent }
        guard !inconsistent.isEmpty else { return nil }
        return inconsistent.map { family in
            let heading = family.family == .ipv4 ? "IPv4" : "IPv6"
            let lines = family.observations.compactMap { observation -> String? in
                guard let ip = observation.ip else { return nil }
                return "\(observation.name): \(ip)"
            }
            return ([heading] + lines).joined(separator: "\n")
        }.joined(separator: "\n")
    }
}

public enum ProbeTargetRole: String, Hashable, Sendable {
    case service
    case telemetry
}

public enum ProbeExpectation: String, Hashable, Sendable {
    case reachable
    case rejected
}

public struct ProbeTarget: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let url: URL
    public let group: String
    public let role: ProbeTargetRole
    public let expectation: ProbeExpectation

    public init(
        id: String,
        name: String,
        url: URL,
        group: String,
        role: ProbeTargetRole = .service,
        expectation: ProbeExpectation = .reachable
    ) {
        self.id = id
        self.name = name
        self.url = url
        self.group = group
        self.role = role
        self.expectation = expectation
    }

    public static let serviceTargets: [ProbeTarget] = [
        ProbeTarget(id: "google", name: "Google", url: URL(string: "https://google.com")!, group: "基准"),
        ProbeTarget(id: "github", name: "GitHub", url: URL(string: "https://github.com")!, group: "基准"),
        ProbeTarget(id: "claude-web", name: "Claude", url: URL(string: "https://claude.ai")!, group: "Claude"),
        ProbeTarget(id: "anthropic-api", name: "Anthropic API", url: URL(string: "https://api.anthropic.com")!, group: "Claude"),
        ProbeTarget(id: "platform", name: "Claude Platform", url: URL(string: "https://platform.claude.com")!, group: "Claude"),
    ]

    public static let telemetryTargets: [ProbeTarget] = [
        ProbeTarget(
            id: "statsig",
            name: "Statsig",
            url: URL(string: "https://statsig.anthropic.com")!,
            group: "遥测",
            role: .telemetry,
            expectation: .rejected
        ),
        ProbeTarget(
            id: "sentry",
            name: "Sentry",
            url: URL(string: "https://sentry.io")!,
            group: "遥测",
            role: .telemetry,
            expectation: .rejected
        ),
    ]

    public static let standard = serviceTargets + telemetryTargets
}

public struct TargetProbeResult: Identifiable, Equatable, Sendable {
    public var id: String { target.id }
    public let target: ProbeTarget
    public let outcome: ProbeOutcome
    public let latencyMilliseconds: Int
    public let statusCode: Int?
    public let location: String?
    public let timing: ProbeTiming?

    public init(
        target: ProbeTarget,
        outcome: ProbeOutcome,
        latencyMilliseconds: Int,
        statusCode: Int? = nil,
        location: String? = nil,
        timing: ProbeTiming? = nil
    ) {
        self.target = target
        self.outcome = outcome
        self.latencyMilliseconds = latencyMilliseconds
        self.statusCode = statusCode
        self.location = location
        self.timing = timing
    }

    public var expectationSatisfied: Bool {
        switch target.expectation {
        case .reachable:
            return outcome.pathReachable
        case .rejected:
            guard isConclusive else { return false }
            return !outcome.pathReachable
        }
    }

    public func satisfiesPolicy(hasServiceBaseline: Bool) -> Bool {
        switch target.expectation {
        case .reachable:
            return expectationSatisfied
        case .rejected:
            return RemoteDiagnosticsService.telemetryPolicySatisfied(
                self,
                hasServiceBaseline: hasServiceBaseline
            )
        }
    }

    public var requiresAttention: Bool {
        guard !isCancelled else { return false }
        switch target.expectation {
        case .reachable:
            return !expectationSatisfied || outcome.requiresAttention
        case .rejected:
            return !expectationSatisfied
        }
    }

    private var isCancelled: Bool {
        if case .cancelled = outcome { return true }
        return false
    }

    private var isConclusive: Bool {
        guard !isCancelled else { return false }
        if case .offline = outcome { return false }
        return true
    }
}

public enum RemoteAddressClassification: String, Equatable, Sendable {
    case ipv4
    case ipv6
    case fakeIPv4
    case ipv4Mapped
    case ipv4MappedFakeIPv4
    case invalid
}

public struct ProbeTiming: Equatable, Sendable {
    public let dnsMilliseconds: Int?
    public let connectionMilliseconds: Int?
    public let tlsMilliseconds: Int?
    public let firstByteMilliseconds: Int?
    public let totalMilliseconds: Int

    public init(
        dnsMilliseconds: Int?,
        connectionMilliseconds: Int?,
        tlsMilliseconds: Int?,
        firstByteMilliseconds: Int?,
        totalMilliseconds: Int
    ) {
        self.dnsMilliseconds = dnsMilliseconds
        self.connectionMilliseconds = connectionMilliseconds
        self.tlsMilliseconds = tlsMilliseconds
        self.firstByteMilliseconds = firstByteMilliseconds
        self.totalMilliseconds = totalMilliseconds
    }
}

private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

private final class ProbeMetricsDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var recordedTiming: ProbeTiming?

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didFinishCollecting metrics: URLSessionTaskMetrics
    ) {
        let transaction = metrics.transactionMetrics.last
        let total = Self.durationMilliseconds(from: metrics.taskInterval.start, to: metrics.taskInterval.end) ?? 0
        let timing = ProbeTiming(
            dnsMilliseconds: Self.durationMilliseconds(
                from: transaction?.domainLookupStartDate,
                to: transaction?.domainLookupEndDate
            ),
            connectionMilliseconds: Self.durationMilliseconds(
                from: transaction?.connectStartDate,
                to: transaction?.connectEndDate
            ),
            tlsMilliseconds: Self.durationMilliseconds(
                from: transaction?.secureConnectionStartDate,
                to: transaction?.secureConnectionEndDate
            ),
            firstByteMilliseconds: Self.durationMilliseconds(
                from: transaction?.requestStartDate,
                to: transaction?.responseStartDate
            ),
            totalMilliseconds: total
        )
        lock.lock()
        recordedTiming = timing
        lock.unlock()
    }

    func timing(totalFallback: Int) -> ProbeTiming {
        lock.lock()
        let timing = recordedTiming
        lock.unlock()
        guard let timing else {
            return ProbeTiming(
                dnsMilliseconds: nil,
                connectionMilliseconds: nil,
                tlsMilliseconds: nil,
                firstByteMilliseconds: nil,
                totalMilliseconds: totalFallback
            )
        }
        return ProbeTiming(
            dnsMilliseconds: timing.dnsMilliseconds,
            connectionMilliseconds: timing.connectionMilliseconds,
            tlsMilliseconds: timing.tlsMilliseconds,
            firstByteMilliseconds: timing.firstByteMilliseconds,
            totalMilliseconds: timing.totalMilliseconds > 0 ? timing.totalMilliseconds : totalFallback
        )
    }

    private static func durationMilliseconds(from start: Date?, to end: Date?) -> Int? {
        guard let start, let end else { return nil }
        return max(0, Int(end.timeIntervalSince(start) * 1_000))
    }
}

struct EgressSourceDefinition: Equatable, Sendable {
    let id: String
    let name: String
    let url: URL
}

struct EgressFetchResult: Sendable {
    let observation: EgressSourceObservation
    let geo: IPGeo?
}

public enum RemoteDiagnosticsService {
    static let egressSources: [EgressSourceDefinition] = [
        EgressSourceDefinition(
            id: "ipapi",
            name: "ipapi.co",
            url: URL(string: "https://ipapi.co/json/")!
        ),
        EgressSourceDefinition(
            id: "ipify",
            name: "api.ipify.org",
            url: URL(string: "https://api.ipify.org?format=json")!
        ),
    ]

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 10
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.connectionProxyDictionary = [:]
        return URLSession(
            configuration: configuration,
            delegate: NoRedirectDelegate(),
            delegateQueue: nil
        )
    }()

    public static func fetchEgress(
        runner: any CommandRunning = SystemCommandRunner()
    ) async -> EgressSnapshot {
        let results = await withTaskGroup(of: EgressFetchResult.self, returning: [EgressFetchResult].self) { group in
            for source in egressSources {
                for family in [AddressFamily.ipv4, .ipv6] {
                    group.addTask {
                        let command = egressCommand(source: source, family: family)
                        let result = await runner.run(command)
                        return parseEgressResult(result, source: source, family: family)
                    }
                }
            }
            var values: [EgressFetchResult] = []
            for await value in group { values.append(value) }
            return values
        }
        let observations = results.map(\.observation).sorted { $0.id < $1.id }
        let preferredGeo = results.first {
            $0.observation.requestedFamily == .ipv4 && $0.geo != nil
        }?.geo ?? results.first(where: { $0.geo != nil })?.geo
        return makeEgressSnapshot(observations: observations, geo: preferredGeo)
    }

    static func makeEgressSnapshot(
        observations: [EgressSourceObservation],
        geo: IPGeo?,
        capturedAt: Date = Date()
    ) -> EgressSnapshot {
        let addresses = observations.compactMap(\.ip)
        let unique = Set(addresses)
        return EgressSnapshot(
            capturedAt: capturedAt,
            observations: observations,
            consensusIP: unique.count == 1 ? unique.first : nil,
            isConsistent: observations.count >= 2 && addresses.count == observations.count && unique.count == 1,
            geo: geo
        )
    }

    public static func lookup(ip raw: String) async -> IPGeo? {
        let ip = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidIPAddress(ip),
              let encoded = ip.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://ipapi.co/\(encoded)/json/") else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.setValue("ProxyPulse/4.0", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  let geo = try? JSONDecoder().decode(IPGeo.self, from: data),
                  let returnedIP = geo.ip,
                  isValidIPAddress(returnedIP) else { return nil }
            return geo
        } catch {
            return nil
        }
    }

    public static func probe(_ target: ProbeTarget) async -> TargetProbeResult {
        let started = ContinuousClock.now
        let metricsDelegate = ProbeMetricsDelegate()
        let probeSession = URLSession(
            configuration: makeConfiguration(),
            delegate: metricsDelegate,
            delegateQueue: nil
        )
        defer { probeSession.invalidateAndCancel() }
        var request = URLRequest(url: target.url, timeoutInterval: 8)
        request.httpMethod = "HEAD"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("ProxyPulse/4.0", forHTTPHeaderField: "User-Agent")
        do {
            let (_, response) = try await probeSession.data(for: request)
            let latency = milliseconds(since: started)
            let timing = metricsDelegate.timing(totalFallback: latency)
            guard let http = response as? HTTPURLResponse else {
                return TargetProbeResult(
                    target: target,
                    outcome: .transportFailure(code: -1),
                    latencyMilliseconds: latency,
                    timing: timing
                )
            }
            let location = http.value(forHTTPHeaderField: "Location")
            return TargetProbeResult(
                target: target,
                outcome: ProbeClassifier.classify(statusCode: http.statusCode, location: location),
                latencyMilliseconds: latency,
                statusCode: http.statusCode,
                location: location,
                timing: timing
            )
        } catch let error as URLError {
            let latency = milliseconds(since: started)
            return TargetProbeResult(
                target: target,
                outcome: ProbeClassifier.classify(urlError: error),
                latencyMilliseconds: latency,
                timing: metricsDelegate.timing(totalFallback: latency)
            )
        } catch is CancellationError {
            let latency = milliseconds(since: started)
            return TargetProbeResult(
                target: target,
                outcome: .cancelled,
                latencyMilliseconds: latency,
                timing: metricsDelegate.timing(totalFallback: latency)
            )
        } catch {
            let latency = milliseconds(since: started)
            return TargetProbeResult(
                target: target,
                outcome: .transportFailure(code: (error as NSError).code),
                latencyMilliseconds: latency,
                timing: metricsDelegate.timing(totalFallback: latency)
            )
        }
    }

    static let egressMetadataMarker = "\n__PROXYPULSE_META__\t"

    static func egressCommand(
        source: EgressSourceDefinition,
        family: AddressFamily
    ) -> CommandRequest {
        CommandRequest(
            executableURL: URL(fileURLWithPath: "/usr/bin/curl"),
            arguments: [
                "--disable",
                family == .ipv4 ? "--ipv4" : "--ipv6",
                "--silent",
                "--show-error",
                "--noproxy", "*",
                "--proto", "=https",
                "--connect-timeout", "8",
                "--max-time", "9",
                "--user-agent", "ProxyPulse/4.0",
                "--header", "Accept: application/json",
                "--write-out", "\(egressMetadataMarker)%{http_code}\t%{remote_ip}",
                source.url.absoluteString,
            ],
            timeout: 10
        )
    }

    static func parseEgressResult(
        _ result: CommandResult,
        source: EgressSourceDefinition,
        family: AddressFamily
    ) -> EgressFetchResult {
        let identifier = "\(source.id)-\(family.rawValue)"
        func failure(_ message: String, remoteAddress: String? = nil) -> EgressFetchResult {
            EgressFetchResult(
                observation: EgressSourceObservation(
                    id: identifier,
                    name: source.name,
                    requestedFamily: family,
                    ip: nil,
                    remoteAddress: remoteAddress,
                    error: message
                ),
                geo: nil
            )
        }

        if result.timedOut { return failure("连接超时") }
        if let launchError = result.launchError { return failure(launchError) }
        guard result.terminationStatus == 0 else {
            return failure(curlFailureMessage(result.terminationStatus))
        }
        guard let marker = result.standardOutput.range(of: egressMetadataMarker, options: .backwards) else {
            return failure("响应元数据缺失")
        }
        let body = String(result.standardOutput[..<marker.lowerBound])
        let metadata = result.standardOutput[marker.upperBound...].split(separator: "\t", omittingEmptySubsequences: false)
        guard let codeText = metadata.first,
              let statusCode = Int(codeText) else { return failure("HTTP 状态缺失") }
        let remoteAddress: String? = {
            guard metadata.count > 1 else { return nil }
            let value = String(metadata[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        }()
        guard (200...299).contains(statusCode) else {
            return failure("HTTP \(statusCode)", remoteAddress: remoteAddress)
        }
        guard let data = body.data(using: .utf8) else {
            return failure("响应编码无效", remoteAddress: remoteAddress)
        }

        let ip: String?
        let geo: IPGeo?
        if source.id == "ipapi" {
            let decoded = try? JSONDecoder().decode(IPGeo.self, from: data)
            ip = decoded?.ip
            geo = decoded
        } else {
            struct Response: Decodable { let ip: String }
            let decoded = try? JSONDecoder().decode(Response.self, from: data)
            ip = decoded?.ip
            geo = nil
        }
        guard let ip, publicAddressFamily(of: ip) == family else {
            let label = family == .ipv4 ? "IPv4" : "IPv6"
            return failure("未获得公网 \(label) 地址", remoteAddress: remoteAddress)
        }
        return EgressFetchResult(
            observation: EgressSourceObservation(
                id: identifier,
                name: source.name,
                requestedFamily: family,
                ip: ip,
                remoteAddress: remoteAddress
            ),
            geo: geo
        )
    }

    private static func curlFailureMessage(_ status: Int32?) -> String {
        switch status {
        case 6: return "DNS 失败"
        case 7: return "连接失败"
        case 28: return "连接超时"
        case 35, 51, 58, 60: return "TLS 失败"
        case let status?: return "curl 退出 \(status)"
        case nil: return "curl 未启动"
        }
    }

    private static func milliseconds(since instant: ContinuousClock.Instant) -> Int {
        let duration = instant.duration(to: .now)
        return Int(duration.components.seconds * 1_000)
            + Int(duration.components.attoseconds / 1_000_000_000_000_000)
    }

    private static func makeConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 10
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.connectionProxyDictionary = [:]
        return configuration
    }

    private static func transportMessage(_ error: Error) -> String {
        guard let urlError = error as? URLError else { return "请求失败" }
        switch ProbeClassifier.classify(urlError: urlError) {
        case .dnsFailure: return "DNS 失败"
        case .timeout: return "连接超时"
        case .connectionRefused: return "连接被拒绝"
        case .tlsFailure: return "TLS 失败"
        case .connectionLost: return "连接中断"
        case .offline: return "网络不可达"
        case .cancelled: return "已取消"
        default: return "请求失败"
        }
    }

    public static func classifyRemoteAddress(_ raw: String) -> RemoteAddressClassification {
        let address = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var ipv4 = in_addr()
        if address.withCString({ inet_pton(AF_INET, $0, &ipv4) }) == 1 {
            let bytes = withUnsafeBytes(of: &ipv4) { Array($0) }
            return isBenchmarkIPv4(bytes) ? .fakeIPv4 : .ipv4
        }

        var ipv6 = in6_addr()
        guard address.withCString({ inet_pton(AF_INET6, $0, &ipv6) }) == 1 else {
            return .invalid
        }
        let bytes = withUnsafeBytes(of: &ipv6) { Array($0) }
        if isIPv4Mapped(bytes) {
            return isBenchmarkIPv4(Array(bytes[12..<16])) ? .ipv4MappedFakeIPv4 : .ipv4Mapped
        }
        return .ipv6
    }

    static func addressFamily(of raw: String) -> AddressFamily? {
        switch classifyRemoteAddress(raw) {
        case .ipv4, .fakeIPv4:
            return .ipv4
        case .ipv6:
            return .ipv6
        case .ipv4Mapped, .ipv4MappedFakeIPv4, .invalid:
            return nil
        }
    }

    static func publicAddressFamily(of raw: String) -> AddressFamily? {
        let address = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var ipv4 = in_addr()
        if address.withCString({ inet_pton(AF_INET, $0, &ipv4) }) == 1 {
            let bytes = withUnsafeBytes(of: &ipv4) { Array($0) }
            return isGloballyRoutableIPv4(bytes) ? .ipv4 : nil
        }

        var ipv6 = in6_addr()
        guard address.withCString({ inet_pton(AF_INET6, $0, &ipv6) }) == 1 else { return nil }
        let bytes = withUnsafeBytes(of: &ipv6) { Array($0) }
        return isGloballyRoutableIPv6(bytes) ? .ipv6 : nil
    }

    private static func isGloballyRoutableIPv4(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 4 else { return false }
        let first = bytes[0]
        let second = bytes[1]

        if first == 0 || first == 10 || first == 127 { return false }
        if first == 100 && (64...127).contains(second) { return false }
        if first == 169 && second == 254 { return false }
        if first == 172 && (16...31).contains(second) { return false }
        if first == 192 && second == 168 { return false }
        if first == 192 && second == 0 && bytes[2] == 0 { return false }
        if first == 192 && second == 0 && bytes[2] == 2 { return false }
        if first == 192 && second == 88 && bytes[2] == 99 { return false }
        if isBenchmarkIPv4(bytes) { return false }
        if first == 198 && second == 51 && bytes[2] == 100 { return false }
        if first == 203 && second == 0 && bytes[2] == 113 { return false }
        if first >= 224 { return false }
        return true
    }

    private static func isGloballyRoutableIPv6(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 16 else { return false }
        if bytes.allSatisfy({ $0 == 0 }) { return false }
        if bytes.dropLast().allSatisfy({ $0 == 0 }) && bytes.last == 1 { return false }
        if isIPv4Mapped(bytes) { return false }
        if bytes.prefix(12).allSatisfy({ $0 == 0 }) { return false }
        if bytes[0] & 0xfe == 0xfc { return false }
        if bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80 { return false }
        if bytes[0] == 0xfe && bytes[1] & 0xc0 == 0xc0 { return false }
        if bytes[0] == 0xff { return false }
        if bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x0d && bytes[3] == 0xb8 { return false }
        return true
    }

    private static func isIPv4Mapped(_ bytes: [UInt8]) -> Bool {
        bytes.count == 16
            && bytes[0..<10].allSatisfy { $0 == 0 }
            && bytes[10] == 0xff
            && bytes[11] == 0xff
    }

    private static func isBenchmarkIPv4(_ bytes: [UInt8]) -> Bool {
        bytes.count == 4 && bytes[0] == 198 && (bytes[1] == 18 || bytes[1] == 19)
    }

    private static func isValidIPAddress(_ raw: String) -> Bool {
        addressFamily(of: raw) != nil
    }
}
