import Foundation

// MARK: - Baseline-gated diagnostics presentation

public struct DiagnosticsDisplayStatus: Equatable, Sendable {
    public let text: String
    public let detail: String?
    public let severity: StatusRowSeverity

    public init(text: String, detail: String? = nil, severity: StatusRowSeverity) {
        self.text = text
        self.detail = detail
        self.severity = severity
    }
}

public enum TelemetryProbeTone: String, Equatable, Sendable {
    case positive
    case warning
    case neutral
}

public struct TelemetryProbePresentation: Equatable, Sendable {
    public let text: String
    public let symbol: String
    public let tone: TelemetryProbeTone

    public init(text: String, symbol: String, tone: TelemetryProbeTone) {
        self.text = text
        self.symbol = symbol
        self.tone = tone
    }
}

public struct DiagnosticsTargetRowPresentation: Identifiable, Equatable, Sendable {
    public var id: String { target.id }
    public let target: ProbeTarget
    public let result: TargetProbeResult?
    public let placeholderText: String?

    public init(
        target: ProbeTarget,
        result: TargetProbeResult?,
        placeholderText: String?
    ) {
        self.target = target
        self.result = result
        self.placeholderText = placeholderText
    }
}

extension RemoteDiagnosticsService {
    private static func deduplicatedResults(
        _ results: some Collection<TargetProbeResult>
    ) -> [TargetProbeResult] {
        var byID: [String: TargetProbeResult] = [:]
        for result in results {
            byID[result.target.id] = result
        }
        return Array(byID.values)
    }

    public static func hasServiceBaseline(
        _ results: some Collection<TargetProbeResult>
    ) -> Bool {
        deduplicatedResults(results).contains {
            $0.target.role == .service && $0.outcome.pathReachable
        }
    }

    public static func telemetryPolicySatisfied(
        _ result: TargetProbeResult,
        hasServiceBaseline: Bool
    ) -> Bool {
        guard hasServiceBaseline, result.target.expectation == .rejected else {
            return false
        }
        return result.expectationSatisfied
    }

    public static func evaluateServiceDisplay(
        _ results: some Collection<TargetProbeResult>,
        isRunning: Bool
    ) -> DiagnosticsDisplayStatus {
        let unique = deduplicatedResults(results)
        let targets = ProbeTarget.serviceTargets
        let targetIDs = Set(targets.map(\.id))
        let scoped = unique.filter { targetIDs.contains($0.target.id) || $0.target.role == .service }
        let total = targets.count
        let completed = scoped.count
        guard completed > 0 else {
            return DiagnosticsDisplayStatus(
                text: isRunning ? "检测中…" : "待诊断",
                detail: isRunning ? "0 / \(total)" : "显式诊断后验证",
                severity: .unavailable
            )
        }
        let reachable = scoped.filter { $0.outcome.pathReachable }.count
        let attention = scoped.filter(\.requiresAttention).count
        if isRunning {
            return DiagnosticsDisplayStatus(
                text: "\(reachable) / \(completed) 可达",
                detail: attention > 0
                    ? "\(attention) 项需查看阶段，已完成 \(completed) / \(total)"
                    : "已完成 \(completed) / \(total)",
                severity: attention == 0 && reachable == completed ? .normal : .attention
            )
        }
        if attention == 0 && reachable < completed {
            return DiagnosticsDisplayStatus(
                text: "\(reachable) / \(total) 路径可达",
                detail: "诊断已取消",
                severity: .unavailable
            )
        }
        return DiagnosticsDisplayStatus(
            text: "\(reachable) / \(total) 路径可达",
            detail: attention > 0
                ? "\(attention) 项需查看阶段"
                : (completed == total ? "全部核心目标已响应" : "诊断结果未完成"),
            severity: attention == 0 && completed == total && reachable == total ? .normal : .attention
        )
    }

    public static func evaluateTelemetryDisplay(
        _ results: some Collection<TargetProbeResult>,
        isRunning: Bool
    ) -> DiagnosticsDisplayStatus {
        let unique = deduplicatedResults(results)
        let targets = ProbeTarget.telemetryTargets
        let targetIDs = Set(targets.map(\.id))
        let scoped = unique.filter { targetIDs.contains($0.target.id) || $0.target.role == .telemetry }
        let total = targets.count
        let completed = scoped.count
        guard completed > 0 else {
            return DiagnosticsDisplayStatus(
                text: isRunning ? "检测中…" : "待验证",
                detail: isRunning ? "0 / \(total)" : "预期结果：传输层拒绝",
                severity: .unavailable
            )
        }

        let reachable = scoped.filter { $0.outcome.pathReachable }.count
        let baseline = hasServiceBaseline(unique)
        if !baseline {
            if reachable > 0 {
                return DiagnosticsDisplayStatus(
                    text: "\(reachable) 项仍可达",
                    detail: "核心服务基线尚未建立，且遥测端点仍可访问",
                    severity: .attention
                )
            }
            return DiagnosticsDisplayStatus(
                text: "证据不足",
                detail: "核心服务尚未建立可用网络基线",
                severity: .unavailable
            )
        }

        let rejected = scoped.filter {
            telemetryPolicySatisfied($0, hasServiceBaseline: baseline)
        }.count
        let offlineCount = scoped.filter {
            if case .offline = $0.outcome { return true }
            return false
        }.count
        let cancelledCount = scoped.filter {
            if case .cancelled = $0.outcome { return true }
            return false
        }.count
        let inconclusive = offlineCount + cancelledCount
        if isRunning {
            return DiagnosticsDisplayStatus(
                text: "\(rejected) / \(completed) 符合拒绝策略",
                detail: inconclusive > 0
                    ? "\(inconclusive) 项缺少有效网络基线，已完成 \(completed) / \(total)"
                    : "已完成 \(completed) / \(total)",
                severity: inconclusive > 0
                    ? .unavailable
                    : (reachable == 0 ? .normal : .attention)
            )
        }
        if reachable > 0 {
            return DiagnosticsDisplayStatus(
                text: "\(reachable) 项仍可达",
                detail: completed == total ? "展开高级诊断查看实际响应" : "诊断结果未完成",
                severity: .attention
            )
        }
        if offlineCount > 0 {
            return DiagnosticsDisplayStatus(
                text: "证据不足",
                detail: "\(offlineCount) 项缺少有效网络基线",
                severity: .unavailable
            )
        }
        if cancelledCount > 0 {
            return DiagnosticsDisplayStatus(
                text: "证据不足",
                detail: "诊断已取消",
                severity: .unavailable
            )
        }
        if completed < total {
            return DiagnosticsDisplayStatus(
                text: "证据不足",
                detail: "诊断结果未完成",
                severity: .unavailable
            )
        }
        return DiagnosticsDisplayStatus(
            text: "\(rejected) / \(total) 符合拒绝策略",
            detail: "核心服务可达且两条遥测均连接失败时，判定符合拒绝策略",
            severity: .normal
        )
    }

    public static func evaluateDiagnosticsSummary(
        _ results: some Collection<TargetProbeResult>,
        isRunning: Bool,
        isCancelled: Bool = false,
        progressText: String? = nil
    ) -> DiagnosticsDisplayStatus {
        let unique = deduplicatedResults(results)
        let total = ProbeTarget.standard.count
        if isCancelled {
            return DiagnosticsDisplayStatus(
                text: "诊断已取消（完成 \(unique.count)/\(total)）",
                detail: "重新运行可获取完整 7 端点结论",
                severity: .unavailable
            )
        }
        if isRunning {
            return DiagnosticsDisplayStatus(
                text: progressText ?? "正在诊断",
                detail: "5 个核心服务与 2 个遥测端点",
                severity: .unavailable
            )
        }
        guard !unique.isEmpty else {
            return DiagnosticsDisplayStatus(
                text: "7 个端点待诊断",
                detail: "5 个核心服务与 2 个遥测端点",
                severity: .unavailable
            )
        }

        let serviceStatus = evaluateServiceDisplay(unique, isRunning: false)
        let telemetryStatus = evaluateTelemetryDisplay(unique, isRunning: false)
        let severity: StatusRowSeverity
        if serviceStatus.severity == .attention || telemetryStatus.severity == .attention {
            severity = .attention
        } else if serviceStatus.severity == .unavailable || telemetryStatus.severity == .unavailable {
            severity = .unavailable
        } else {
            severity = .normal
        }

        let serviceTotal = ProbeTarget.serviceTargets.count
        let telemetryTotal = ProbeTarget.telemetryTargets.count
        let serviceIDs = Set(ProbeTarget.serviceTargets.map(\.id))
        let telemetryIDs = Set(ProbeTarget.telemetryTargets.map(\.id))
        let reachableServices = unique.filter {
            (serviceIDs.contains($0.target.id) || $0.target.role == .service)
                && $0.outcome.pathReachable
        }.count
        let baseline = hasServiceBaseline(unique)

        guard baseline else {
            let reachableTelemetry = unique.filter {
                (telemetryIDs.contains($0.target.id) || $0.target.role == .telemetry)
                    && $0.outcome.pathReachable
            }.count
            if reachableTelemetry > 0 {
                return DiagnosticsDisplayStatus(
                    text: "核心 \(reachableServices)/\(serviceTotal)，遥测 \(reachableTelemetry) 项仍可达",
                    detail: "核心服务基线尚未建立，且遥测端点仍可访问",
                    severity: .attention
                )
            }
            return DiagnosticsDisplayStatus(
                text: "核心 \(reachableServices)/\(serviceTotal)，遥测 基线不足",
                detail: "核心服务尚未建立可用网络基线",
                severity: severity
            )
        }

        if telemetryStatus.severity == .unavailable {
            return DiagnosticsDisplayStatus(
                text: "核心 \(reachableServices)/\(serviceTotal)，遥测 \(telemetryStatus.text)",
                detail: serviceStatus.severity == .normal
                    ? (telemetryStatus.detail ?? "展开高级诊断查看各端点阶段与耗时")
                    : "展开高级诊断查看各端点阶段与耗时",
                severity: severity
            )
        }

        let rejectedTelemetry = unique.filter {
            (telemetryIDs.contains($0.target.id) || $0.target.role == .telemetry)
                && telemetryPolicySatisfied($0, hasServiceBaseline: baseline)
        }.count
        return DiagnosticsDisplayStatus(
            text: "核心 \(reachableServices)/\(serviceTotal)，遥测 \(rejectedTelemetry)/\(telemetryTotal)",
            detail: severity == .normal
                ? "核心服务可达且遥测符合拒绝策略"
                : "展开高级诊断查看各端点阶段与耗时",
            severity: severity
        )
    }

    public static func evaluateTargetRows(
        results: [String: TargetProbeResult],
        isRunning: Bool,
        isCancelled: Bool
    ) -> [DiagnosticsTargetRowPresentation] {
        (ProbeTarget.serviceTargets + ProbeTarget.telemetryTargets).map { target in
            let result = results[target.id]
            let placeholderText: String?
            if result != nil {
                placeholderText = nil
            } else if isCancelled {
                placeholderText = "已取消"
            } else if isRunning {
                placeholderText = "诊断中…"
            } else {
                placeholderText = "待诊断"
            }
            return DiagnosticsTargetRowPresentation(
                target: target,
                result: result,
                placeholderText: placeholderText
            )
        }
    }

    public static func failureStagePhrase(for outcome: ProbeOutcome) -> String {
        switch outcome {
        case .dnsFailure: return "DNS 解析失败"
        case .timeout: return "连接超时无响应"
        case .connectionRefused: return "连接被拒绝"
        case .tlsFailure: return "TLS 握手失败"
        case .connectionLost: return "连接被中断"
        case .transportFailure: return "传输失败"
        default: return "连接失败"
        }
    }

    public static func evaluateTelemetryProbeRow(
        _ result: TargetProbeResult,
        hasServiceBaseline: Bool
    ) -> TelemetryProbePresentation {
        if case .cancelled = result.outcome {
            return TelemetryProbePresentation(text: "已取消", symbol: "minus.circle", tone: .neutral)
        }
        if case .offline = result.outcome {
            return TelemetryProbePresentation(text: "网络基线不可用", symbol: "wifi.slash", tone: .neutral)
        }
        if result.outcome.pathReachable {
            return TelemetryProbePresentation(text: "仍可达，策略需核对", symbol: "exclamationmark.shield.fill", tone: .warning)
        }
        if telemetryPolicySatisfied(result, hasServiceBaseline: hasServiceBaseline) {
            let stage = failureStagePhrase(for: result.outcome)
            return TelemetryProbePresentation(text: "\(stage)，符合拒绝策略", symbol: "checkmark.shield.fill", tone: .positive)
        }
        return TelemetryProbePresentation(text: "基线未建立，暂不计入拒绝判定", symbol: "minus.circle", tone: .neutral)
    }
}
