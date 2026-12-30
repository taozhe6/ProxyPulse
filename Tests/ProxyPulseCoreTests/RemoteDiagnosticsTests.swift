import Foundation
import Testing
@testable import ProxyPulseCore

@Suite("Remote diagnostics")
struct RemoteDiagnosticsTests {
    @Test("allowed egress addresses persist and reload after saving")
    func expectedEgressPreferencePersists() throws {
        let suiteName = "ProxyPulseTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.removePersistentDomain(forName: suiteName)

        defaults.set("198.51.100.8, 2001:db8::8", forKey: ExpectedEgressPreference.key)
        #expect(ExpectedEgressPreference.load(from: defaults) == [
            "198.51.100.8",
            "2001:db8::8",
        ])

        let persisted = ExpectedEgressPreference.save(
            "203.0.113.9，2001:db8::9；203.0.113.9",
            to: defaults
        )
        #expect(persisted == ["203.0.113.9", "2001:db8::9"])
        #expect(defaults.stringArray(forKey: ExpectedEgressPreference.key) == persisted)
        #expect(ExpectedEgressPreference.load(from: defaults) == persisted)

        #expect(ExpectedEgressPreference.save("  ", to: defaults).isEmpty)
        #expect(defaults.object(forKey: ExpectedEgressPreference.key) == nil)
    }

    @Test("diagnostics explanation preference persists and can be restored")
    func diagnosticsExplanationPreference() throws {
        let suiteName = "ProxyPulseTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.removePersistentDomain(forName: suiteName)

        #expect(!DiagnosticsExplanationPreference.isHidden(in: defaults))
        DiagnosticsExplanationPreference.setHidden(true, in: defaults)
        #expect(DiagnosticsExplanationPreference.isHidden(in: defaults))
        DiagnosticsExplanationPreference.setHidden(false, in: defaults)
        #expect(!DiagnosticsExplanationPreference.isHidden(in: defaults))
    }

    @Test("two matching egress sources form a verified consensus")
    func matchingEgressSources() {
        let capturedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let snapshot = RemoteDiagnosticsService.makeEgressSnapshot(
            observations: [
                EgressSourceObservation(id: "a", name: "A", ip: "203.0.113.10"),
                EgressSourceObservation(id: "b", name: "B", ip: "203.0.113.10"),
            ],
            geo: nil,
            capturedAt: capturedAt
        )

        #expect(snapshot.capturedAt == capturedAt)
        #expect(snapshot.consensusIP == "203.0.113.10")
        #expect(snapshot.isConsistent)
    }

    @Test("different or missing egress results stay unverified")
    func unverifiedEgressSources() {
        let different = RemoteDiagnosticsService.makeEgressSnapshot(
            observations: [
                EgressSourceObservation(id: "a", name: "A", ip: "203.0.113.10"),
                EgressSourceObservation(id: "b", name: "B", ip: "2001:db8::10"),
            ],
            geo: nil
        )
        let partial = RemoteDiagnosticsService.makeEgressSnapshot(
            observations: [
                EgressSourceObservation(id: "a", name: "A", ip: "203.0.113.10"),
                EgressSourceObservation(id: "b", name: "B", ip: nil, error: "timeout"),
            ],
            geo: nil
        )

        #expect(different.consensusIP == nil)
        #expect(!different.isConsistent)
        #expect(different.ipv4.state == .partial)
        #expect(different.ipv6.state == .partial)
        #expect(partial.consensusIP == "203.0.113.10")
        #expect(!partial.isConsistent)
    }

    @Test("service and telemetry manifests encode their policy expectations")
    func targetManifest() {
        #expect(ProbeTarget.serviceTargets.count == 5)
        #expect(ProbeTarget.telemetryTargets.count == 2)
        #expect(ProbeTarget.standard.count == 7)
        #expect(Set(ProbeTarget.standard.map(\.id)).count == ProbeTarget.standard.count)
        #expect(ProbeTarget.serviceTargets.map(\.url.absoluteString) == [
            "https://google.com",
            "https://github.com",
            "https://claude.ai",
            "https://api.anthropic.com",
            "https://platform.claude.com",
        ])
        #expect(ProbeTarget.telemetryTargets.map(\.url.absoluteString) == [
            "https://statsig.anthropic.com",
            "https://sentry.io",
        ])
        #expect(!ProbeTarget.standard.contains {
            $0.url.host(percentEncoded: false) == "code.claude.com"
        })
        #expect(ProbeTarget.serviceTargets.allSatisfy {
            $0.role == .service && $0.expectation == .reachable
        })
        #expect(ProbeTarget.telemetryTargets.allSatisfy {
            $0.role == .telemetry && $0.expectation == .rejected
        })
    }

    @Test("probe attention follows the target policy expectation")
    func expectationSemantics() {
        let service = ProbeTarget.serviceTargets[0]
        let telemetry = ProbeTarget.telemetryTargets[0]
        let serviceOK = TargetProbeResult(
            target: service,
            outcome: .success(status: 204),
            latencyMilliseconds: 10
        )
        let serviceConcern = TargetProbeResult(
            target: service,
            outcome: .upstreamError(status: 503),
            latencyMilliseconds: 10
        )
        let telemetryRejected = TargetProbeResult(
            target: telemetry,
            outcome: .connectionRefused,
            latencyMilliseconds: 10
        )
        let telemetryReachable = TargetProbeResult(
            target: telemetry,
            outcome: .accessRestricted(status: 403),
            latencyMilliseconds: 10
        )
        let telemetryCancelled = TargetProbeResult(
            target: telemetry,
            outcome: .cancelled,
            latencyMilliseconds: 10
        )
        let telemetryOffline = TargetProbeResult(
            target: telemetry,
            outcome: .offline,
            latencyMilliseconds: 10
        )

        #expect(serviceOK.expectationSatisfied)
        #expect(!serviceOK.requiresAttention)
        #expect(serviceConcern.expectationSatisfied)
        #expect(serviceConcern.requiresAttention)
        #expect(telemetryRejected.expectationSatisfied)
        #expect(!telemetryRejected.requiresAttention)
        #expect(!telemetryReachable.expectationSatisfied)
        #expect(telemetryReachable.requiresAttention)
        #expect(!telemetryCancelled.expectationSatisfied)
        #expect(!telemetryCancelled.requiresAttention)
        #expect(!telemetryOffline.expectationSatisfied)
        #expect(telemetryOffline.requiresAttention)
    }

    @Test("egress sources match the previous GitHub app")
    func egressSourceManifest() {
        #expect(RemoteDiagnosticsService.egressSources.map(\.name) == [
            "ipapi.co",
            "api.ipify.org",
        ])
        #expect(RemoteDiagnosticsService.egressSources.map(\.url.absoluteString) == [
            "https://ipapi.co/json/",
            "https://api.ipify.org?format=json",
        ])
    }

    @Test("probe timing preserves every network stage")
    func probeTimingStages() {
        let timing = ProbeTiming(
            dnsMilliseconds: 4,
            connectionMilliseconds: 18,
            tlsMilliseconds: 11,
            firstByteMilliseconds: 62,
            totalMilliseconds: 79
        )
        let result = TargetProbeResult(
            target: ProbeTarget.standard[0],
            outcome: .success(status: 200),
            latencyMilliseconds: 82,
            statusCode: 200,
            timing: timing
        )

        #expect(result.timing == timing)
        #expect(result.timing?.totalMilliseconds == 79)
    }

    @Test("egress commands preserve old URLs and force each address family")
    func addressFamilyCommands() {
        for source in RemoteDiagnosticsService.egressSources {
            let ipv4 = RemoteDiagnosticsService.egressCommand(source: source, family: .ipv4)
            let ipv6 = RemoteDiagnosticsService.egressCommand(source: source, family: .ipv6)

            #expect(ipv4.executableURL.path == "/usr/bin/curl")
            #expect(ipv4.arguments.first == "--disable")
            #expect(ipv4.arguments.contains("--ipv4"))
            #expect(!ipv4.arguments.contains("--ipv6"))
            #expect(ipv6.arguments.contains("--ipv6"))
            #expect(!ipv6.arguments.contains("--ipv4"))
            #expect(ipv4.arguments.last == source.url.absoluteString)
            #expect(ipv6.arguments.last == source.url.absoluteString)
            #expect(ipv4.arguments.contains("--noproxy"))
        }
    }

    @Test("curl observations validate the requested address family")
    func addressFamilyParsing() {
        let source = RemoteDiagnosticsService.egressSources[0]
        let output = """
        {"ip":"2606:4700:4700::1111","city":"Test"}
        __PROXYPULSE_META__\t200\t::ffff:198.18.2.4
        """
        let parsed = RemoteDiagnosticsService.parseEgressResult(
            CommandResult(standardOutput: output),
            source: source,
            family: .ipv6
        )
        let mismatch = RemoteDiagnosticsService.parseEgressResult(
            CommandResult(standardOutput: output),
            source: source,
            family: .ipv4
        )

        #expect(parsed.observation.ip == "2606:4700:4700::1111")
        #expect(parsed.observation.remoteAddress == "::ffff:198.18.2.4")
        #expect(parsed.geo?.city == "Test")
        #expect(mismatch.observation.ip == nil)
        #expect(mismatch.observation.error == "未获得公网 IPv4 地址")
    }

    @Test("only globally routable response addresses become egress evidence")
    func publicEgressAddressValidation() {
        let source = RemoteDiagnosticsService.egressSources[0]
        let rejected: [(AddressFamily, String)] = [
            (.ipv4, "10.0.0.1"),
            (.ipv4, "127.0.0.1"),
            (.ipv4, "169.254.8.9"),
            (.ipv4, "198.18.4.5"),
            (.ipv6, "::ffff:8.8.8.8"),
            (.ipv6, "::ffff:198.18.4.5"),
            (.ipv6, "fd00::1"),
            (.ipv6, "fe80::1"),
            (.ipv6, "::1"),
            (.ipv6, "ff02::1"),
        ]

        for (family, address) in rejected {
            let output = """
            {"ip":"\(address)"}
            __PROXYPULSE_META__\t200\t198.18.0.10
            """
            let parsed = RemoteDiagnosticsService.parseEgressResult(
                CommandResult(standardOutput: output),
                source: source,
                family: family
            )

            #expect(parsed.observation.ip == nil, "\(address) must stay out of public egress evidence")
            #expect(parsed.observation.error == "未获得公网 \(family == .ipv4 ? "IPv4" : "IPv6") 地址")
        }

        #expect(RemoteDiagnosticsService.publicAddressFamily(of: "1.1.1.1") == .ipv4)
        #expect(RemoteDiagnosticsService.publicAddressFamily(of: "2606:4700:4700::1111") == .ipv6)
    }

    @Test("remote connection addresses distinguish both Fake-IP forms")
    func remoteAddressClassification() {
        #expect(RemoteDiagnosticsService.classifyRemoteAddress("198.18.2.4") == .fakeIPv4)
        #expect(RemoteDiagnosticsService.classifyRemoteAddress("198.19.255.254") == .fakeIPv4)
        #expect(RemoteDiagnosticsService.classifyRemoteAddress("::ffff:198.18.2.4") == .ipv4MappedFakeIPv4)
        #expect(RemoteDiagnosticsService.classifyRemoteAddress("::ffff:8.8.8.8") == .ipv4Mapped)
        #expect(RemoteDiagnosticsService.classifyRemoteAddress("1.1.1.1") == .ipv4)
        #expect(RemoteDiagnosticsService.classifyRemoteAddress("2606:4700:4700::1111") == .ipv6)
        #expect(RemoteDiagnosticsService.classifyRemoteAddress("invalid") == .invalid)
        #expect(RemoteDiagnosticsService.addressFamily(of: "::ffff:8.8.8.8") == nil)
    }

    @Test("connection targets never participate in public egress consensus")
    func remoteAddressExcludedFromConsensus() {
        let snapshot = RemoteDiagnosticsService.makeEgressSnapshot(
            observations: [
                EgressSourceObservation(
                    id: "a6",
                    name: "A",
                    requestedFamily: .ipv6,
                    ip: nil,
                    remoteAddress: "::ffff:198.18.2.4",
                    error: "未获得公网 IPv6 地址"
                ),
                EgressSourceObservation(
                    id: "b6",
                    name: "B",
                    requestedFamily: .ipv6,
                    ip: nil,
                    remoteAddress: "::ffff:198.18.2.5",
                    error: "未获得公网 IPv6 地址"
                ),
            ],
            geo: nil
        )

        #expect(snapshot.consensusIP == nil)
        #expect(!snapshot.isConsistent)
        #expect(snapshot.ipv6.state == .unavailable)
    }

    @Test("family snapshots verify IPv4 and IPv6 independently")
    func independentFamilySnapshots() {
        let snapshot = RemoteDiagnosticsService.makeEgressSnapshot(
            observations: [
                EgressSourceObservation(id: "a4", name: "A", requestedFamily: .ipv4, ip: "203.0.113.8"),
                EgressSourceObservation(id: "b4", name: "B", requestedFamily: .ipv4, ip: "203.0.113.8"),
                EgressSourceObservation(id: "a6", name: "A", requestedFamily: .ipv6, ip: "2001:db8::8"),
                EgressSourceObservation(id: "b6", name: "B", requestedFamily: .ipv6, ip: nil, error: "DNS 失败"),
            ],
            geo: nil
        )

        #expect(snapshot.ipv4.state == .verified)
        #expect(snapshot.ipv4.consensusIP == "203.0.113.8")
        #expect(snapshot.ipv6.state == .partial)
        #expect(snapshot.ipv6.consensusIP == "2001:db8::8")
    }

    @Test("telemetry rejection verdict requires a reachable core service network baseline")
    func telemetryRejectionRequiresCoreServiceBaseline() {
        for failureOutcome in [ProbeOutcome.dnsFailure, ProbeOutcome.timeout] {
            let results = ProbeTarget.standard.map { target in
                TargetProbeResult(
                    target: target,
                    outcome: failureOutcome,
                    latencyMilliseconds: 120
                )
            }

            let baseline = RemoteDiagnosticsService.hasServiceBaseline(results)
            #expect(!baseline)

            let summary = RemoteDiagnosticsService.evaluateDiagnosticsSummary(
                results,
                isRunning: false
            )
            #expect(summary.text == "核心 0/5，遥测 基线不足")
            #expect(summary.detail == "核心服务尚未建立可用网络基线")
            #expect(summary.severity == .attention)
            #expect(!summary.text.contains("2/2"))
            #expect(!summary.text.contains("·"))
            #expect(!(summary.detail?.contains("·") ?? false))

            let telemetryDisplay = RemoteDiagnosticsService.evaluateTelemetryDisplay(
                results,
                isRunning: false
            )
            #expect(telemetryDisplay.text == "证据不足")
            #expect(telemetryDisplay.detail == "核心服务尚未建立可用网络基线")
            #expect(telemetryDisplay.severity == .unavailable)

            for telemetryResult in results where telemetryResult.target.role == .telemetry {
                #expect(!RemoteDiagnosticsService.telemetryPolicySatisfied(
                    telemetryResult,
                    hasServiceBaseline: baseline
                ))
                #expect(!telemetryResult.satisfiesPolicy(hasServiceBaseline: baseline))

                let row = RemoteDiagnosticsService.evaluateTelemetryProbeRow(
                    telemetryResult,
                    hasServiceBaseline: baseline
                )
                #expect(row.text == "基线未建立，暂不计入拒绝判定")
                #expect(row.symbol == "minus.circle")
                #expect(row.tone == .neutral)
                #expect(!row.text.contains("·"))
            }
        }
    }

    @Test("established core service baseline unlocks positive telemetry rejection and flags reachable telemetry leaks")
    func telemetryPresentationWithCoreServiceBaseline() {
        let healthyServices = ProbeTarget.serviceTargets.map { target in
            TargetProbeResult(
                target: target,
                outcome: .success(status: 200),
                latencyMilliseconds: 45,
                statusCode: 200
            )
        }
        let rejectedTelemetry = [
            TargetProbeResult(
                target: ProbeTarget.telemetryTargets[0],
                outcome: .dnsFailure,
                latencyMilliseconds: 12
            ),
            TargetProbeResult(
                target: ProbeTarget.telemetryTargets[1],
                outcome: .timeout,
                latencyMilliseconds: 8000
            ),
        ]
        let allSatisfied = healthyServices + rejectedTelemetry

        #expect(RemoteDiagnosticsService.hasServiceBaseline(allSatisfied))

        let summary = RemoteDiagnosticsService.evaluateDiagnosticsSummary(
            allSatisfied,
            isRunning: false
        )
        #expect(summary.text == "核心 5/5，遥测 2/2")
        #expect(summary.detail == "核心服务可达且遥测符合拒绝策略")
        #expect(summary.severity == .normal)
        #expect(!summary.text.contains("·"))
        #expect(!(summary.detail?.contains("·") ?? false))

        let dnsRow = RemoteDiagnosticsService.evaluateTelemetryProbeRow(
            rejectedTelemetry[0],
            hasServiceBaseline: true
        )
        #expect(dnsRow.text == "DNS 解析失败，符合拒绝策略")
        #expect(dnsRow.symbol == "checkmark.shield.fill")
        #expect(dnsRow.tone == .positive)
        #expect(!dnsRow.text.contains("·"))

        let timeoutRow = RemoteDiagnosticsService.evaluateTelemetryProbeRow(
            rejectedTelemetry[1],
            hasServiceBaseline: true
        )
        #expect(timeoutRow.text == "连接超时无响应，符合拒绝策略")
        #expect(timeoutRow.symbol == "checkmark.shield.fill")
        #expect(timeoutRow.tone == .positive)
        #expect(!timeoutRow.text.contains("·"))

        // Telemetry leak (HTTP 403) must surface warning shield regardless of baseline
        let leakedTelemetry = TargetProbeResult(
            target: ProbeTarget.telemetryTargets[0],
            outcome: .accessRestricted(status: 403),
            latencyMilliseconds: 30,
            statusCode: 403
        )
        let leakRow = RemoteDiagnosticsService.evaluateTelemetryProbeRow(
            leakedTelemetry,
            hasServiceBaseline: false
        )
        #expect(leakRow.text == "仍可达，策略需核对")
        #expect(leakRow.symbol == "exclamationmark.shield.fill")
        #expect(leakRow.tone == .warning)
    }

    @Test("zero result cancellation shows cancelled summary and seven cancelled target rows")
    func cancelledDiagnosticsWithZeroResults() {
        let results: [String: TargetProbeResult] = [:]
        let summary = RemoteDiagnosticsService.evaluateDiagnosticsSummary(
            results.values,
            isRunning: false,
            isCancelled: true
        )
        #expect(summary.text == "诊断已取消（完成 0/7）")
        #expect(summary.detail == "重新运行可获取完整 7 端点结论")
        #expect(summary.severity == .unavailable)

        let rows = RemoteDiagnosticsService.evaluateTargetRows(
            results: results,
            isRunning: false,
            isCancelled: true
        )
        #expect(rows.count == 7)
        #expect(rows.map(\.target.id) == (
            ProbeTarget.serviceTargets + ProbeTarget.telemetryTargets
        ).map(\.id))
        #expect(rows.allSatisfy { $0.result == nil && $0.placeholderText == "已取消" })
    }

    @Test("partial cancellation preserves finished results and fills every missing target row")
    func cancelledDiagnosticsWithPartialResults() {
        let finished = Array(ProbeTarget.serviceTargets.prefix(3)).map { target in
            TargetProbeResult(
                target: target,
                outcome: .success(status: 204),
                latencyMilliseconds: 20,
                statusCode: 204
            )
        }
        let telemetry = TargetProbeResult(
            target: ProbeTarget.telemetryTargets[0],
            outcome: .dnsFailure,
            latencyMilliseconds: 15
        )
        let allResults = finished + [telemetry]
        let resultsByID = Dictionary(uniqueKeysWithValues: allResults.map { ($0.id, $0) })

        let summary = RemoteDiagnosticsService.evaluateDiagnosticsSummary(
            resultsByID.values,
            isRunning: false,
            isCancelled: true
        )
        #expect(summary.text == "诊断已取消（完成 4/7）")
        #expect(summary.detail == "重新运行可获取完整 7 端点结论")
        #expect(summary.severity == .unavailable)

        let cancelledRows = RemoteDiagnosticsService.evaluateTargetRows(
            results: resultsByID,
            isRunning: false,
            isCancelled: true
        )
        #expect(cancelledRows.count == 7)
        #expect(cancelledRows.filter { $0.result != nil }.count == 4)
        #expect(cancelledRows.filter { $0.result == nil }.count == 3)
        #expect(cancelledRows.filter { $0.result == nil }.allSatisfy {
            $0.placeholderText == "已取消"
        })
        #expect(cancelledRows.filter { $0.result != nil }.allSatisfy {
            $0.placeholderText == nil
        })

        let runningRows = RemoteDiagnosticsService.evaluateTargetRows(
            results: resultsByID,
            isRunning: true,
            isCancelled: false
        )
        #expect(runningRows.filter { $0.result == nil }.allSatisfy {
            $0.placeholderText == "诊断中…"
        })

        let idleRows = RemoteDiagnosticsService.evaluateTargetRows(
            results: [:],
            isRunning: false,
            isCancelled: false
        )
        #expect(idleRows.count == 7)
        #expect(idleRows.allSatisfy { $0.placeholderText == "待诊断" })
    }

    @Test("unified failure stage phrases serve normal probes and telemetry rejection rows")
    func unifiedTelemetryFailureStageCopy() {
        let cases: [(ProbeOutcome, String)] = [
            (.dnsFailure, "DNS 解析失败"),
            (.timeout, "连接超时无响应"),
            (.connectionRefused, "连接被拒绝"),
            (.tlsFailure, "TLS 握手失败"),
            (.connectionLost, "连接被中断"),
            (.transportFailure(code: -1005), "传输失败"),
        ]
        let target = ProbeTarget.telemetryTargets[0]

        for (outcome, phrase) in cases {
            #expect(RemoteDiagnosticsService.failureStagePhrase(for: outcome) == phrase)
            let result = TargetProbeResult(
                target: target,
                outcome: outcome,
                latencyMilliseconds: 30
            )
            let row = RemoteDiagnosticsService.evaluateTelemetryProbeRow(
                result,
                hasServiceBaseline: true
            )
            #expect(row.text == "\(phrase)，符合拒绝策略")
            #expect(row.symbol == "checkmark.shield.fill")
            #expect(row.tone == .positive)
            #expect(!row.text.contains("失败失败"))
            #expect(!row.text.contains("DNS失败"))
            #expect(!row.text.contains("·"))

            let gatedRow = RemoteDiagnosticsService.evaluateTelemetryProbeRow(
                result,
                hasServiceBaseline: false
            )
            #expect(gatedRow.tone == .neutral)
            #expect(!gatedRow.text.contains("符合拒绝策略"))
        }
    }

    @Test("inconsistency detail groups only inconsistent family sources")
    func inconsistencyDetailScopesToInconsistentFamily() throws {
        let ipv4Address = "1.1.1.1"
        let firstIPv6 = "2606:4700:4700::1111"
        let secondIPv6 = "2606:4700:4700::2222"
        let snapshot = RemoteDiagnosticsService.makeEgressSnapshot(
            observations: [
                EgressSourceObservation(id: "a4", name: "ipapi.co", requestedFamily: .ipv4, ip: ipv4Address),
                EgressSourceObservation(id: "b4", name: "api.ipify.org", requestedFamily: .ipv4, ip: ipv4Address),
                EgressSourceObservation(id: "a6", name: "ipapi.co", requestedFamily: .ipv6, ip: firstIPv6),
                EgressSourceObservation(id: "b6", name: "api.ipify.org", requestedFamily: .ipv6, ip: secondIPv6),
            ],
            geo: nil
        )

        #expect(snapshot.ipv4.state == .verified)
        #expect(snapshot.ipv6.state == .inconsistent)
        let detail = try #require(
            EgressSnapshot.inconsistencyDetail(families: [snapshot.ipv4, snapshot.ipv6])
        )
        let lines = detail.split(separator: "\n").map(String.init)
        #expect(lines.first == "IPv6")
        #expect(!detail.contains(ipv4Address))
        #expect(!lines.contains("IPv4"))
        #expect(lines.contains { $0.contains("ipapi.co") && $0.contains(firstIPv6) })
        #expect(lines.contains { $0.contains("api.ipify.org") && $0.contains(secondIPv6) })
    }

    @Test("allowed egress validation rejects invalid and private tokens while preserving saved preferences")
    func allowedEgressValidationRejectsNonPublicTokens() throws {
        let suiteName = "ProxyPulseTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let initial = ExpectedEgressPreference.validateAndSave("1.1.1.1", to: defaults)
        #expect(initial.succeeded)
        #expect(initial.savedIPs == ["1.1.1.1"])
        #expect(initial.message == "已保存 1 个允许 IP，正在重新校验")

        let rejected = ExpectedEgressPreference.validateAndSave(
            "1.1.1.1, abc, 999.1.1.1, 192.168.1.5, 10.0.0.8, 172.16.0.9, fd00::1, 2606:4700:4700::1111",
            to: defaults
        )
        #expect(!rejected.succeeded)
        #expect(rejected.invalidTokens == [
            "abc",
            "999.1.1.1",
            "192.168.1.5",
            "10.0.0.8",
            "172.16.0.9",
            "fd00::1",
        ])
        #expect(rejected.message == "包含无效公网 IP：\(rejected.invalidTokens.joined(separator: ", "))")
        #expect(rejected.savedIPs == ["1.1.1.1"])
        #expect(ExpectedEgressPreference.load(from: defaults) == ["1.1.1.1"])

        let cleared = ExpectedEgressPreference.validateAndSave(" , \n ", to: defaults)
        #expect(cleared.succeeded)
        #expect(cleared.savedIPs.isEmpty)
        #expect(ExpectedEgressPreference.load(from: defaults).isEmpty)
        #expect(cleared.message.contains("正在重新校验"))
    }

    @Test("allowed egress matching scopes comparison to configured address families")
    func allowedEgressMatchingScopesFamilies() {
        let dualStack = RemoteDiagnosticsService.makeEgressSnapshot(
            observations: [
                EgressSourceObservation(id: "a4", name: "A", requestedFamily: .ipv4, ip: "1.1.1.1"),
                EgressSourceObservation(id: "b4", name: "B", requestedFamily: .ipv4, ip: "1.1.1.1"),
                EgressSourceObservation(id: "a6", name: "A", requestedFamily: .ipv6, ip: "2606:4700:4700::1111"),
                EgressSourceObservation(id: "b6", name: "B", requestedFamily: .ipv6, ip: "2606:4700:4700::1111"),
            ],
            geo: nil
        )
        let families = [dualStack.ipv4, dualStack.ipv6]

        let ipv4Only = ExpectedEgressPreference.evaluateAllowedEgress(
            allowedIPs: ["1.1.1.1"],
            families: families
        )
        #expect(ipv4Only.isSatisfied)
        #expect(ipv4Only.mismatchedIPs.isEmpty)

        let wrongIPv4 = ExpectedEgressPreference.evaluateAllowedEgress(
            allowedIPs: ["8.8.8.8"],
            families: families
        )
        #expect(!wrongIPv4.isSatisfied)
        #expect(wrongIPv4.mismatchedIPs == ["1.1.1.1"])

        let missingIPv4Family = RemoteDiagnosticsService.makeEgressSnapshot(
            observations: [
                EgressSourceObservation(id: "a6", name: "A", requestedFamily: .ipv6, ip: "2606:4700:4700::1111"),
                EgressSourceObservation(id: "b6", name: "B", requestedFamily: .ipv6, ip: "2606:4700:4700::1111"),
            ],
            geo: nil
        )
        let unobservedConfiguredFamily = ExpectedEgressPreference.evaluateAllowedEgress(
            allowedIPs: ["1.1.1.1"],
            families: [missingIPv4Family.ipv4, missingIPv4Family.ipv6]
        )
        #expect(!unobservedConfiguredFamily.isSatisfied)
    }
}
