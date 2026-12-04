import Cocoa
import QuartzCore
import SwiftUI

// MARK: - View state

private enum LocalSnapshotPhase: Equatable {
    case idle
    case loading
    case ready
    case failed(String)
}

private enum RemoteDiagnosticsPhase: Equatable {
    case idle
    case running(completed: Int, total: Int)
    case completed(Date)
    case cancelled
}

private enum EgressIdentityPhase: Equatable {
    case idle
    case loading
    case ready(Date)
}

private struct DisplayStatus {
    let text: String
    let detail: String?
    let severity: StatusRowSeverity
}

private struct OverviewDisplay {
    let title: String
    let detail: String
    let status: OverviewStatus
}

// MARK: - View model

@MainActor
private final class VM: ObservableObject {
    @Published var snapshot: NetworkSnapshot?
    @Published var assessment: NetworkAssessment?
    @Published var localPhase: LocalSnapshotPhase = .idle
    @Published var diagnosticsPhase: RemoteDiagnosticsPhase = .idle
    @Published var egressPhase: EgressIdentityPhase = .idle
    @Published var egress: EgressSnapshot?
    @Published var probeResults: [String: TargetProbeResult] = [:]
    @Published var showsDiagnosticsConsent = false
    @Published var diagnosticsExplanationHidden = false
    @Published var expectedEgressIPs: [String] = []
    @Published var lookupInput = ""
    @Published var lookupResult: IPGeo?
    @Published var lookupRunning = false
    @Published var lookupFailed = false

    private let detector = NetworkDetector()
    private var localTask: Task<Void, Never>?
    private var egressTask: Task<Void, Never>?
    private var diagnosticsTask: Task<Void, Never>?
    private var lookupTask: Task<Void, Never>?
    private var localGeneration = 0
    private var egressGeneration = 0
    private var diagnosticsGeneration = 0
    private let remoteDiagnosticsEnabled: Bool
    private let egressIdentityEnabled: Bool
    private let preferences: UserDefaults
    private var diagnosticsConsentID: UUID?

    init(
        remoteDiagnosticsEnabled: Bool = true,
        egressIdentityEnabled: Bool = true,
        preferences: UserDefaults = .standard,
        previewEgress: EgressSnapshot? = nil
    ) {
        self.remoteDiagnosticsEnabled = remoteDiagnosticsEnabled
        self.egressIdentityEnabled = egressIdentityEnabled
        self.preferences = preferences
        expectedEgressIPs = ExpectedEgressPreference.load(from: preferences)
        lookupInput = expectedEgressIPs.first ?? ""
        diagnosticsExplanationHidden = DiagnosticsExplanationPreference.isHidden(
            in: preferences
        )
        if let previewEgress {
            egress = previewEgress
            egressPhase = .ready(previewEgress.capturedAt)
        }
    }

    var localIsLoading: Bool {
        if case .loading = localPhase { return true }
        return false
    }

    var diagnosticsIsRunning: Bool {
        if case .running = diagnosticsPhase { return true }
        return false
    }

    var egressIsLoading: Bool {
        if case .loading = egressPhase { return true }
        return false
    }

    var diagnosticsProgressText: String? {
        guard case .running(let completed, let total) = diagnosticsPhase else { return nil }
        return "正在诊断 \(completed)/\(total)"
    }

    var egressDisplay: DisplayStatus {
        guard let egress else {
            if egressIsLoading {
                return DisplayStatus(
                    text: "正在校验出口…",
                    detail: "ipapi.co 与 api.ipify.org · IPv4 / IPv6",
                    severity: .unavailable
                )
            }
            return DisplayStatus(
                text: "等待常规校验",
                detail: "打开面板或刷新时读取两个既定来源",
                severity: .unavailable
            )
        }
        let families = [egress.ipv4, egress.ipv6]
        let observed = families.flatMap { $0.observations.compactMap(\.ip) }
        let uniqueObserved = Array(Set(observed)).sorted()
        let inconsistent = families.filter { $0.state == .inconsistent }
        if !inconsistent.isEmpty {
            let labels = inconsistent.map { familyLabel($0.family) }.joined(separator: " / ")
            return DisplayStatus(
                text: "\(labels) 来源分歧",
                detail: uniqueObserved.joined(separator: " / "),
                severity: .attention
            )
        }
        guard !observed.isEmpty else {
            return DisplayStatus(text: "验证失败", detail: "IPv4 与 IPv6 均无出口结果", severity: .attention)
        }
        if !expectedEgressIPs.isEmpty {
            let mismatches = uniqueObserved.filter {
                !expectedEgressIPs.contains($0)
            }
            if !mismatches.isEmpty {
                return DisplayStatus(
                    text: "出口策略不符",
                    detail: mismatches.joined(separator: " / "),
                    severity: .attention
                )
            }
        }

        let verified = families.filter { $0.state == .verified }
        let partial = families.filter { $0.state == .partial }
        if verified.count == 2 {
            let detail = expectedEgressIPs.isEmpty
                ? familyAddressDetail(families)
                : "IPv4 与 IPv6 均符合保存的出口策略"
            return DisplayStatus(text: "IPv4 / IPv6 已验证", detail: detail, severity: .normal)
        }
        if verified.count == 1, let family = verified.first {
            let other = families.first { $0.family != family.family }
            let otherText: String
            if other?.state == .partial {
                otherText = "单来源已观测"
            } else if other?.family == .ipv6 {
                switch snapshot?.ipv6.path {
                case .tunneled:
                    otherText = "路径已捕获，公网身份未形成"
                case .unavailable:
                    otherText = "本机路径未启用"
                default:
                    otherText = "无公网结果"
                }
            } else {
                otherText = "无公网结果"
            }
            let localFamilyUnavailable = other?.family == .ipv6 && {
                guard let path = snapshot?.ipv6.path else { return false }
                if case .unavailable = path { return true }
                return false
            }()
            return DisplayStatus(
                text: "\(familyLabel(family.family)) 已验证",
                detail: "\(family.consensusIP ?? "") · \(familyLabel(other?.family ?? .ipv6)) \(otherText)",
                severity: localFamilyUnavailable ? .normal : .attention
            )
        }
        let labels = partial.map { familyLabel($0.family) }.joined(separator: " / ")
        return DisplayStatus(
            text: "\(labels) 已观测",
            detail: "每个地址族需要第二来源交叉验证",
            severity: .attention
        )
    }

    private func familyLabel(_ family: AddressFamily) -> String {
        family == .ipv4 ? "IPv4" : "IPv6"
    }

    private func familyAddressDetail(_ families: [EgressFamilySnapshot]) -> String {
        families.compactMap { family in
            family.consensusIP.map { "\(familyLabel(family.family)) \($0)" }
        }.joined(separator: " · ")
    }

    var serviceDisplay: DisplayStatus {
        let targets = ProbeTarget.serviceTargets
        let targetIDs = Set(targets.map(\.id))
        let results = probeResults.values.filter { targetIDs.contains($0.target.id) }
        let total = targets.count
        let completed = results.count
        guard completed > 0 else {
            return DisplayStatus(
                text: diagnosticsIsRunning ? "检测中…" : "待诊断",
                detail: diagnosticsIsRunning ? "0 / \(total)" : "显式诊断后验证",
                severity: .unavailable
            )
        }
        let reachable = results.filter { $0.outcome.pathReachable }.count
        let attention = results.filter(\.requiresAttention).count
        if diagnosticsIsRunning {
            return DisplayStatus(
                text: "\(reachable) / \(completed) 可达",
                detail: attention > 0
                    ? "\(attention) 项需查看阶段 · 已完成 \(completed) / \(total)"
                    : "已完成 \(completed) / \(total)",
                severity: attention == 0 && reachable == completed ? .normal : .attention
            )
        }
        return DisplayStatus(
            text: "\(reachable) / \(total) 路径可达",
            detail: attention > 0
                ? "\(attention) 项需查看阶段"
                : (completed == total ? "全部核心目标已响应" : "诊断结果未完成"),
            severity: attention == 0 && completed == total ? .normal : .attention
        )
    }

    var telemetryDisplay: DisplayStatus {
        let targets = ProbeTarget.telemetryTargets
        let targetIDs = Set(targets.map(\.id))
        let results = probeResults.values.filter { targetIDs.contains($0.target.id) }
        let total = targets.count
        let completed = results.count
        guard completed > 0 else {
            return DisplayStatus(
                text: diagnosticsIsRunning ? "检测中…" : "待验证",
                detail: diagnosticsIsRunning ? "0 / \(total)" : "预期结果：传输层拒绝",
                severity: .unavailable
            )
        }

        let serviceBaseline = probeResults.values.contains {
            $0.target.role == .service && $0.outcome.pathReachable
        }
        guard serviceBaseline else {
            return DisplayStatus(
                text: "证据不足",
                detail: "核心服务尚未建立可用网络基线",
                severity: .unavailable
            )
        }

        let rejected = results.filter(\.expectationSatisfied).count
        let reachable = results.filter { $0.outcome.pathReachable }.count
        let inconclusive = results.filter { result in
            switch result.outcome {
            case .offline, .cancelled: return true
            default: return false
            }
        }.count
        if diagnosticsIsRunning {
            return DisplayStatus(
                text: "\(rejected) / \(completed) 拒绝断言符合",
                detail: inconclusive > 0
                    ? "\(inconclusive) 项缺少有效网络基线 · 已完成 \(completed) / \(total)"
                    : "已完成 \(completed) / \(total)",
                severity: inconclusive > 0
                    ? .unavailable
                    : (reachable == 0 ? .normal : .attention)
            )
        }
        if inconclusive > 0 {
            return DisplayStatus(
                text: "证据不足",
                detail: "\(inconclusive) 项缺少有效网络基线",
                severity: .unavailable
            )
        }
        if completed < total {
            return DisplayStatus(
                text: "证据不足",
                detail: "诊断结果未完成",
                severity: .unavailable
            )
        }
        if completed == total, rejected == total {
            return DisplayStatus(
                text: "\(rejected) / \(total) 拒绝断言符合",
                detail: "Statsig 与 Sentry 传输失败 · 与拒绝策略一致",
                severity: .normal
            )
        }
        return DisplayStatus(
            text: "\(reachable) 项仍可达",
            detail: completed == total ? "展开高级诊断查看实际响应" : "诊断结果未完成",
            severity: .attention
        )
    }

    var diagnosticsSummaryDisplay: DisplayStatus {
        if diagnosticsIsRunning {
            return DisplayStatus(
                text: diagnosticsProgressText ?? "正在诊断",
                detail: "5 个核心服务 · 2 个遥测拒绝断言",
                severity: .unavailable
            )
        }
        guard !probeResults.isEmpty else {
            return DisplayStatus(
                text: "7 个端点待诊断",
                detail: "5 个核心服务 · 2 个遥测拒绝断言",
                severity: .unavailable
            )
        }

        let serviceSeverity = serviceDisplay.severity
        let telemetrySeverity = telemetryDisplay.severity
        let severity: StatusRowSeverity
        if serviceSeverity == .attention || telemetrySeverity == .attention {
            severity = .attention
        } else if serviceSeverity == .unavailable || telemetrySeverity == .unavailable {
            severity = .unavailable
        } else {
            severity = .normal
        }
        let serviceIDs = Set(ProbeTarget.serviceTargets.map(\.id))
        let telemetryIDs = Set(ProbeTarget.telemetryTargets.map(\.id))
        let reachableServices = probeResults.values.filter {
            serviceIDs.contains($0.target.id) && $0.outcome.pathReachable
        }.count
        let rejectedTelemetry = probeResults.values.filter {
            telemetryIDs.contains($0.target.id) && $0.expectationSatisfied
        }.count
        return DisplayStatus(
            text: "核心 \(reachableServices)/5 · 遥测 \(rejectedTelemetry)/2",
            detail: severity == .normal
                ? "核心服务路径可达 · 遥测拒绝断言符合"
                : "展开高级诊断查看各端点阶段与耗时",
            severity: severity
        )
    }

    var timezoneDisplay: DisplayStatus {
        guard let identifier = egress?.geo?.timezone,
              let remote = TimeZone(identifier: identifier) else {
            return DisplayStatus(text: "待验证", detail: "由 ipapi.co 提供", severity: .unavailable)
        }
        let now = Date()
        let local = TimeZone.current
        let matches = remote.secondsFromGMT(for: now) == local.secondsFromGMT(for: now)
        return DisplayStatus(
            text: matches ? "一致" : "偏移不同",
            detail: "\(local.identifier) · \(identifier)",
            severity: matches ? .normal : .attention
        )
    }

    var overviewDisplay: OverviewDisplay? {
        guard let assessment else { return nil }
        var remoteConcerns: [String] = []
        if egress != nil, egressDisplay.severity == .attention {
            remoteConcerns.append("出口")
        }
        if !probeResults.isEmpty, serviceDisplay.severity == .attention {
            remoteConcerns.append("核心服务")
        }
        if probeResults.values.contains(where: { $0.target.role == .telemetry }),
           telemetryDisplay.severity != .normal {
            remoteConcerns.append("遥测策略")
        }
        guard assessment.overview == .healthy, !remoteConcerns.isEmpty else {
            return OverviewDisplay(
                title: assessment.title,
                detail: assessment.detail,
                status: assessment.overview
            )
        }
        return OverviewDisplay(
            title: "全量 TUN · 结果需关注",
            detail: "\(assessment.detail) · \(remoteConcerns.joined(separator: "、"))",
            status: .attention
        )
    }

    func refreshLocalSnapshot() {
        localTask?.cancel()
        localGeneration += 1
        let generation = localGeneration
        localPhase = .loading
        localTask = Task { [weak self] in
            guard let self else { return }
            let captured = await detector.capture()
            guard !Task.isCancelled, generation == localGeneration else { return }
            snapshot = captured
            assessment = NetworkAssessment.evaluate(captured)
            localPhase = .ready
        }
    }

    func refreshRoutineStatus() {
        refreshLocalSnapshot()
        refreshEgressIdentity()
    }

    func refreshEgressIdentity() {
        guard egressIdentityEnabled else { return }
        egressTask?.cancel()
        egressGeneration += 1
        let generation = egressGeneration
        egressPhase = .loading
        egressTask = Task { [weak self] in
            guard let self else { return }
            let result = await RemoteDiagnosticsService.fetchEgress()
            guard !Task.isCancelled, generation == egressGeneration else { return }
            egress = result
            egressPhase = .ready(result.capturedAt)
        }
    }

    @discardableResult
    func setExpectedEgressIPs(_ raw: String) -> [String] {
        let persisted = ExpectedEgressPreference.save(raw, to: preferences)
        expectedEgressIPs = persisted
        return persisted
    }

    func setDiagnosticsExplanationHidden(_ hidden: Bool) {
        diagnosticsExplanationHidden = hidden
        DiagnosticsExplanationPreference.setHidden(hidden, in: preferences)
    }

    func requestDiagnostics() {
        diagnosticsConsentID = UUID()
        if diagnosticsExplanationHidden {
            consumeDiagnosticsAuthorization()
        } else {
            showsDiagnosticsConsent = true
        }
    }

    func cancelDiagnosticsConsent() {
        diagnosticsConsentID = nil
        showsDiagnosticsConsent = false
    }

    func confirmDiagnosticsConsent(hideFutureExplanation: Bool) {
        guard diagnosticsConsentID != nil, showsDiagnosticsConsent else { return }
        showsDiagnosticsConsent = false
        setDiagnosticsExplanationHidden(hideFutureExplanation)
        consumeDiagnosticsAuthorization()
    }

    private func consumeDiagnosticsAuthorization() {
        guard diagnosticsConsentID != nil else { return }
        diagnosticsConsentID = nil
        startAuthorizedDiagnostics()
    }

    private func startAuthorizedDiagnostics() {
        guard remoteDiagnosticsEnabled else { return }
        diagnosticsTask?.cancel()
        diagnosticsGeneration += 1
        let generation = diagnosticsGeneration
        let targets = ProbeTarget.standard
        let total = targets.count
        probeResults = [:]
        diagnosticsPhase = .running(completed: 0, total: total)

        diagnosticsTask = Task { [weak self] in
            guard let self else { return }
            await withTaskGroup(of: TargetProbeResult.self) { group in
                for target in targets {
                    group.addTask {
                        await RemoteDiagnosticsService.probe(target)
                    }
                }

                var completed = 0
                for await result in group {
                    guard !Task.isCancelled, generation == self.diagnosticsGeneration else {
                        group.cancelAll()
                        return
                    }
                    self.probeResults[result.id] = result
                    completed += 1
                    self.diagnosticsPhase = .running(completed: completed, total: total)
                }
            }
            guard !Task.isCancelled, generation == diagnosticsGeneration else { return }
            diagnosticsPhase = .completed(Date())
        }
    }

    func cancelDiagnostics() {
        diagnosticsGeneration += 1
        diagnosticsTask?.cancel()
        diagnosticsTask = nil
        diagnosticsPhase = .cancelled
    }

    func lookupIP() {
        guard remoteDiagnosticsEnabled else {
            lookupFailed = true
            return
        }
        let input = lookupInput
        lookupTask?.cancel()
        lookupRunning = true
        lookupFailed = false
        lookupResult = nil
        lookupTask = Task { [weak self] in
            guard let self else { return }
            let result = await RemoteDiagnosticsService.lookup(ip: input)
            guard !Task.isCancelled else { return }
            lookupResult = result
            lookupFailed = result == nil
            lookupRunning = false
        }
    }

}

// MARK: - Content view

private extension Notification.Name {
    static let proxyPulsePanelDidShow = Notification.Name(
        "com.user.proxy-pulse.panel-did-show"
    )
}

private enum PanelMetrics {
    static let size = NSSize(width: 304, height: 580)
    static let cornerRadius: CGFloat = 16
}

private struct ContentView: View {
    @StateObject private var vm: VM
    @State private var advancedExpanded = false
    @State private var auxiliaryExpanded = false
    @State private var evidenceExpanded = false
    @State private var egressDetailsExpanded = false
    @State private var expectedEgressDraft = ""
    @State private var expectedEgressSaveMessage: String?

    init(
        remoteDiagnosticsEnabled: Bool = true,
        egressIdentityEnabled: Bool = true,
        preferences: UserDefaults = .standard,
        previewEgress: EgressSnapshot? = nil
    ) {
        _vm = StateObject(
            wrappedValue: VM(
                remoteDiagnosticsEnabled: remoteDiagnosticsEnabled,
                egressIdentityEnabled: egressIdentityEnabled,
                preferences: preferences,
                previewEgress: previewEgress
            )
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
                .opacity(0.55)
            ScrollView(.vertical) {
                VStack(spacing: 12) {
                    overview
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    networkPathSection
                    egressIdentitySection
                    diagnosticsSection
                    detailSections
                }
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 14)
            }
            .scrollIndicators(.automatic)
        }
        .frame(width: PanelMetrics.size.width, height: PanelMetrics.size.height)
        .background(Color.clear)
        .foregroundStyle(.primary)
        .sheet(isPresented: $vm.showsDiagnosticsConsent) {
            DiagnosticsConsentView(
                onCancel: { vm.cancelDiagnosticsConsent() },
                onStart: { hideFutureExplanation in
                    vm.confirmDiagnosticsConsent(
                        hideFutureExplanation: hideFutureExplanation
                    )
                }
            )
        }
        .onReceive(
            NotificationCenter.default.publisher(for: .proxyPulsePanelDidShow)
        ) { _ in
            expectedEgressDraft = vm.expectedEgressIPs.joined(separator: ", ")
            expectedEgressSaveMessage = nil
            vm.refreshRoutineStatus()
        }
        .task {
            expectedEgressDraft = vm.expectedEgressIPs.joined(separator: ", ")
#if DEBUG
            if ProcessInfo.processInfo.environment[
                "PROXYPULSE_UI_QA_CONSENT"
            ] == "1" {
                try? await Task<Never, Never>.sleep(for: .milliseconds(650))
                vm.requestDiagnostics()
            }
#endif
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Label("Proxy Pulse", systemImage: "network")
                .font(.headline)
            Spacer()
            if vm.localIsLoading || vm.egressIsLoading {
                ProgressView()
                    .controlSize(.small)
            }
            Button {
                vm.refreshRoutineStatus()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .frame(width: 14, height: 14)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .controlSize(.small)
            .help("刷新网络路径与出口身份")
            .accessibilityLabel("刷新网络路径与出口身份")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    @ViewBuilder
    private var overview: some View {
        if let display = vm.overviewDisplay {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: overviewSymbol(display.status))
                    .foregroundStyle(overviewColor(display.status))
                    .font(.title3)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(display.title)
                        .font(.headline)
                    Text(display.detail)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .accessibilityElement(children: .combine)
        } else if vm.localIsLoading {
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text("正在读取本地网络状态…")
                    .foregroundStyle(.secondary)
            }
        } else {
            Label("网络证据待采集", systemImage: "questionmark.circle")
                .foregroundStyle(.secondary)
        }
    }

    private var primaryPathRows: [NetworkStatusRow] {
        let visible = Set(["ipv4", "ipv6", "dns"])
        return vm.assessment?.statusRows.filter { visible.contains($0.id) } ?? []
    }

    private var networkPathSection: some View {
        VStack(spacing: 0) {
            sectionTitle("本地路径")
            ForEach(Array(primaryPathRows.enumerated()), id: \.element.id) { index, row in
                if index > 0 {
                    hairline
                }
                statusRow(row)
            }
        }
    }

    private func statusRow(_ row: NetworkStatusRow) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: rowSymbol(row.severity))
                .foregroundStyle(rowColor(row.severity))
                .font(.callout)
                .frame(width: 16, height: 18)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(row.label)
                        .foregroundStyle(.primary)
                    Spacer(minLength: 8)
                    Text(row.value)
                        .font(.callout.weight(.medium))
                        .monospacedDigit()
                        .multilineTextAlignment(.trailing)
                        .lineLimit(1)
                        .minimumScaleFactor(0.78)
                }
                if let detail = pathSummaryDetail(row) {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilitySummary(
            label: row.label,
            value: row.value,
            detail: row.detail,
            severity: row.severity
        ))
        .padding(.vertical, 8)
        .frame(minHeight: 42)
    }

    private func pathSummaryDetail(_ row: NetworkStatusRow) -> String? {
        guard let detail = row.detail, !detail.isEmpty else { return nil }
        let readable = detail
            .replacingOccurrences(of: "scutil --nwi（辅助）", with: "系统网络状态（辅助）")
            .replacingOccurrences(of: "scutil --nwi", with: "系统网络状态")
            .replacingOccurrences(of: "scutil --nc status", with: "已连接网络服务")
            .replacingOccurrences(of: "scutil --dns", with: "系统 DNS 配置")
        return "证据 · \(readable)"
    }

    private func displayStatusRow(label: String, status: DisplayStatus) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: rowSymbol(status.severity))
                .foregroundStyle(rowColor(status.severity))
                .font(.callout)
                .frame(width: 16, height: 18)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(label)
                        .foregroundStyle(.primary)
                    Spacer(minLength: 8)
                    Text(status.text)
                        .font(.callout.weight(.medium))
                        .monospacedDigit()
                        .multilineTextAlignment(.trailing)
                        .lineLimit(1)
                        .minimumScaleFactor(0.74)
                }
                if let detail = status.detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilitySummary(
            label: label,
            value: status.text,
            detail: status.detail,
            severity: status.severity
        ))
        .padding(.vertical, 8)
        .frame(minHeight: 42)
    }

    private var egressIdentitySection: some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionTitle("出口身份")

            let status = vm.egressDisplay
            HStack(alignment: .top, spacing: 10) {
                if vm.egressIsLoading {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 18, height: 18)
                } else {
                    Image(systemName: rowSymbol(status.severity))
                        .foregroundStyle(rowColor(status.severity))
                        .font(.title3)
                        .frame(width: 18)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(status.text)
                        .font(.headline)
                        .monospacedDigit()
                    if let detail = status.detail {
                        Text(detail)
                            .font(.callout)
                            .monospacedDigit()
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text(egressUpdateDetail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 8)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(accessibilitySummary(
                label: "出口身份",
                value: status.text,
                detail: status.detail,
                severity: status.severity
            ))

            hairline

            disclosureHeader(
                title: "来源与连接说明",
                systemImage: "point.3.connected.trianglepath.dotted",
                isExpanded: egressDetailsExpanded,
                detail: "2 来源 · IPv4 / IPv6"
            ) {
                withAnimation(.snappy(duration: 0.22)) {
                    egressDetailsExpanded.toggle()
                }
            }
            .accessibilityIdentifier("egress-details-disclosure")
            if egressDetailsExpanded {
                VStack(alignment: .leading, spacing: 10) {
                    egressIdentityDetails
                }
                .padding(.leading, 25)
                .padding(.trailing, 2)
                .padding(.bottom, 10)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    private var egressUpdateDetail: String {
        if let capturedAt = vm.egress?.capturedAt {
            return "常规校验 · \(capturedAt.formatted(date: .omitted, time: .shortened))"
        }
        return "常规校验 · ipapi.co + api.ipify.org"
    }

    private var diagnosticsSection: some View {
        VStack(spacing: 0) {
            sectionTitle("目标状态")
            displayStatusRow(label: "网络诊断", status: vm.diagnosticsSummaryDisplay)
            hairline
            diagnosticsAction
        }
    }

    private var detailSections: some View {
        VStack(spacing: 0) {
            disclosureHeader(
                title: "高级诊断",
                systemImage: "waveform.path.ecg",
                isExpanded: advancedExpanded,
                detail: "5 核心服务 · 2 遥测拒绝"
            ) {
                withAnimation(.snappy(duration: 0.22)) {
                    advancedExpanded.toggle()
                }
            }
            if advancedExpanded {
                VStack(alignment: .leading, spacing: 9) {
                    advancedDiagnostics
                }
                .padding(.leading, 25)
                .padding(.trailing, 2)
                .padding(.bottom, 10)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            hairline

            disclosureHeader(
                title: "辅助配置",
                systemImage: "switch.2",
                isExpanded: auxiliaryExpanded,
                detail: auxiliarySummary
            ) {
                withAnimation(.snappy(duration: 0.22)) {
                    auxiliaryExpanded.toggle()
                }
            }
            if auxiliaryExpanded {
                VStack(alignment: .leading, spacing: 9) {
                    auxiliaryConfiguration
                }
                .padding(.leading, 25)
                .padding(.trailing, 2)
                .padding(.bottom, 10)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    @ViewBuilder
    private var diagnosticsAction: some View {
        if vm.diagnosticsIsRunning {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(vm.diagnosticsProgressText ?? "正在诊断")
                    .foregroundStyle(.secondary)
                Button("取消", role: .cancel) {
                    vm.cancelDiagnostics()
                }
                .buttonStyle(.glass)
                .controlSize(.small)
            }
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .trailing)
        } else {
            Button {
                vm.requestDiagnostics()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "waveform.path.ecg")
                        .foregroundStyle(.secondary)
                        .frame(width: 16)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("网络诊断…")
                            .foregroundStyle(.primary)
                        Text(
                            vm.diagnosticsExplanationHidden
                                ? "直接运行 7 个固定端点"
                                : "首次运行前显示端点与隐私说明"
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
                .padding(.vertical, 8)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("运行网络诊断")
        }
    }

    @ViewBuilder
    private var egressIdentityDetails: some View {
        Text("请求 URL 固定。连接地址由 DNS/CDN 与 TUN Fake‑IP 映射动态分配，解析刷新后可能变化；公网出口身份取自服务响应体。")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

        if let egress = vm.egress {
            ForEach([egress.ipv4, egress.ipv6]) { family in
                Text(
                    "\(family.family == .ipv4 ? "IPv4" : "IPv6") · \(egressStateText(family))"
                )
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

                ForEach(family.observations) { observation in
                    egressObservationRow(observation)
                }
            }

            if let geo = egress.geo {
                let location = [geo.city, geo.region, geo.country_name]
                    .compactMap { $0 }
                    .joined(separator: ", ")
                let profile = [
                    location.isEmpty ? nil : location,
                    geo.org,
                    geo.timezone,
                ].compactMap { $0 }.joined(separator: " · ")
                if !profile.isEmpty {
                    Text(profile)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } else {
            Text(vm.egressIsLoading ? "正在读取两个既定出口来源…" : "出口结果待刷新。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        Divider()

        VStack(alignment: .leading, spacing: 6) {
            Text("允许的出口 IP")
                .font(.caption.weight(.semibold))
            HStack(spacing: 6) {
                TextField("多个 IP 可用逗号分隔", text: $expectedEgressDraft)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("expected-egress-field")
                    .onSubmit {
                        saveExpectedEgressDraft()
                    }
                Button("保存") {
                    saveExpectedEgressDraft()
                }
                .buttonStyle(.glass)
                .controlSize(.small)
                .accessibilityIdentifier("expected-egress-save")
            }
            Text("留空时记录身份；填写后常规校验会核对出口策略。")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let expectedEgressSaveMessage {
                Label(expectedEgressSaveMessage, systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
                    .transition(.opacity)
            }
        }
        .onChange(of: expectedEgressDraft) { _, newValue in
            let persisted = vm.expectedEgressIPs.joined(separator: ", ")
            if newValue != persisted {
                expectedEgressSaveMessage = nil
            }
        }
    }

    private func saveExpectedEgressDraft() {
        let persisted = vm.setExpectedEgressIPs(expectedEgressDraft)
        expectedEgressDraft = persisted.joined(separator: ", ")
        withAnimation(.easeOut(duration: 0.15)) {
            expectedEgressSaveMessage = persisted.isEmpty
                ? "允许出口已清除"
                : "已保存 \(persisted.count) 个出口"
        }
    }

    private func egressObservationRow(
        _ observation: EgressSourceObservation
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(observation.name)
                    .font(.callout)
                Spacer(minLength: 8)
                Text(observation.ip ?? observation.error ?? "无结果")
                    .font(.callout.weight(.medium))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            if let sourceURL = egressSourceURL(observation) {
                Text(sourceURL)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            if let remoteAddress = observation.remoteAddress {
                Text("\(transportAddressLabel(remoteAddress)) \(remoteAddress)")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
    }

    @ViewBuilder
    private var advancedDiagnostics: some View {
        let serviceResults = vm.probeResults.values.filter { $0.target.role == .service }
        if !serviceResults.isEmpty {
            Text("核心服务（预期可达）")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.top, 4)
            ForEach(ProbeTarget.serviceTargets) { target in
                if let result = vm.probeResults[target.id] {
                    probeRow(result)
                }
            }
        } else {
            Text("网络诊断后显示 5 个核心服务与 2 个遥测拒绝断言。")
                .font(.callout)
                .foregroundStyle(.secondary)
        }

        let telemetryResults = vm.probeResults.values.filter { $0.target.role == .telemetry }
        if !telemetryResults.isEmpty {
            Text("遥测拒绝验证（预期拒绝）")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.top, 4)
            Text("Statsig 与 Sentry 传输失败时，结果与两条遥测拒绝策略一致；核心服务可达性提供网络基线。")
                .font(.caption)
                .foregroundStyle(.primary)
            ForEach(ProbeTarget.telemetryTargets) { target in
                if let result = vm.probeResults[target.id] {
                    probeRow(result)
                }
            }
        }

        disclosureHeader(
            title: "本地证据",
            systemImage: "doc.text.magnifyingglass",
            isExpanded: evidenceExpanded
        ) {
            withAnimation(.snappy(duration: 0.22)) {
                evidenceExpanded.toggle()
            }
        }
        if evidenceExpanded {
            VStack(alignment: .leading, spacing: 7) {
                rawEvidence
            }
            .padding(.leading, 25)
        }

        ipLookup

        HStack(spacing: 12) {
            Link("Claude", destination: URL(string: "https://claude.ai/new")!)
            Link("Usage", destination: URL(string: "https://claude.ai/settings/usage")!)
            Link("PixelScan", destination: URL(string: "https://pixelscan.net/")!)
            Link("IP2Location", destination: URL(string: "https://www.ip2location.com/")!)
        }
        .font(.caption)
    }

    private func probeRow(_ result: TargetProbeResult) -> some View {
        let display = result.target.expectation == .rejected
            ? telemetryProbeDisplay(result)
            : probeDisplay(result.outcome)
        let timingStages = probeTimingStages(result.timing)
        return LabeledContent {
            VStack(alignment: .trailing, spacing: 1) {
                HStack(spacing: 5) {
                    Text(display.text)
                        .font(.callout)
                    if result.latencyMilliseconds > 0 {
                        Text("\(result.timing?.totalMilliseconds ?? result.latencyMilliseconds) ms")
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Image(systemName: display.symbol)
                        .foregroundStyle(display.color)
                        .accessibilityHidden(true)
                }
                if !timingStages.isEmpty {
                    Text(timingStages.joined(separator: " · "))
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
            }
        } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text(result.target.name)
                Text(result.target.url.absoluteString)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
            }
            .help(result.target.url.absoluteString)
        }
        .accessibilityElement(children: .combine)
    }

    private func egressSourceURL(_ observation: EgressSourceObservation) -> String? {
        RemoteDiagnosticsService.egressSources
            .first { $0.name == observation.name }?
            .url.absoluteString
    }

    private func transportAddressLabel(_ raw: String) -> String {
        switch RemoteDiagnosticsService.classifyRemoteAddress(raw) {
        case .fakeIPv4:
            return "TUN 连接目标 · Fake‑IP"
        case .ipv4MappedFakeIPv4:
            return "TUN 连接目标 · IPv4‑mapped Fake‑IP"
        case .ipv4Mapped:
            return "TUN 连接目标 · IPv4‑mapped"
        case .ipv4, .ipv6:
            return "TUN 连接目标"
        case .invalid:
            return "连接元数据"
        }
    }

    private func egressStateText(_ snapshot: EgressFamilySnapshot) -> String {
        switch snapshot.state {
        case .verified: return "双来源一致"
        case .partial: return "单来源已观测"
        case .inconsistent: return "来源分歧"
        case .unavailable: return "无可用结果"
        }
    }

    private func probeTimingStages(_ timing: ProbeTiming?) -> [String] {
        guard let timing else { return [] }
        return [
            timing.dnsMilliseconds.map { "DNS \($0)" },
            timing.connectionMilliseconds.map { "连接 \($0)" },
            timing.tlsMilliseconds.map { "TLS \($0)" },
            timing.firstByteMilliseconds.map { "TTFB \($0) ms" },
        ].compactMap { $0 }
    }

    @ViewBuilder
    private var rawEvidence: some View {
        if let snapshot = vm.snapshot {
            ForEach(snapshot.networkInformation.ipv6, id: \.name) { interface in
                let value = [interface.name, interface.address]
                    .compactMap { $0 }
                    .joined(separator: " · ")
                evidenceLine(label: "NWI IPv6", value: value)
            }
            if !snapshot.ipv6DefaultInterfaces.isEmpty {
                evidenceLine(
                    label: "IPv6 默认接口",
                    value: snapshot.ipv6DefaultInterfaces.joined(separator: " / ")
                )
            }
            ForEach(snapshot.ipv4.routes, id: \.destination) { route in
                evidenceLine(label: "IPv4 \(route.destination)", value: route.interfaceName ?? route.failure ?? "无结果")
            }
            ForEach(snapshot.ipv6.routes, id: \.destination) { route in
                evidenceLine(label: "IPv6 \(route.destination)", value: route.interfaceName ?? route.failure ?? "无结果")
            }
            ForEach(snapshot.errors.indices, id: \.self) { index in
                let issue = snapshot.errors[index]
                evidenceLine(label: issue.source, value: issue.message)
            }
        } else {
            Text("暂无本地证据")
                .foregroundStyle(.secondary)
        }
    }

    private func evidenceLine(label: String, value: String) -> some View {
        LabeledContent(label) {
            Text(value)
                .font(.caption)
                .monospacedDigit()
                .textSelection(.enabled)
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 5)
    }

    private var hairline: some View {
        Rectangle()
            .fill(Color(nsColor: .separatorColor))
            .frame(height: 0.5)
    }

    private func disclosureHeader(
        title: String,
        systemImage: String,
        isExpanded: Bool,
        detail: String? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .foregroundStyle(.secondary)
                    .frame(width: 16)
                Text(title)
                    .foregroundStyle(.primary)
                Spacer()
                if let detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
            }
            .contentShape(Rectangle())
            .padding(.vertical, 9)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(isExpanded ? "已展开" : "已折叠")
    }

    private var auxiliarySummary: String {
        guard let snapshot = vm.snapshot else { return "本地证据" }
        return "\(snapshot.secondaryTunnels.count) TUN · \(snapshot.unverifiedTunnels.count) 待确认 · \(snapshot.proxyAssets.count) 资产"
    }

    @ViewBuilder
    private var auxiliaryConfiguration: some View {
        Toggle(
            "诊断前显示说明",
            isOn: Binding(
                get: { !vm.diagnosticsExplanationHidden },
                set: { vm.setDiagnosticsExplanationHidden(!$0) }
            )
        )
        Text("开启后，每次点击网络诊断都会先显示固定端点、可见数据与超时说明。")
            .font(.caption)
            .foregroundStyle(.secondary)

        Divider()

        if let snapshot = vm.snapshot {
            if snapshot.secondaryTunnels.isEmpty && snapshot.unverifiedTunnels.isEmpty {
                LabeledContent("辅助 TUN", value: "无")
            } else {
                ForEach(snapshot.secondaryTunnels) { tunnel in
                    LabeledContent(tunnel.name) {
                        Text(tunnel.interfaceName ?? "接口未公开")
                            .monospacedDigit()
                    }
                }
                ForEach(snapshot.unverifiedTunnels) { tunnel in
                    LabeledContent(tunnel.name) {
                        Text("扩展已连接 · 数据通道待确认")
                            .foregroundStyle(.secondary)
                    }
                }
            }

            let proxyValue = snapshot.systemProxy.isActive
                ? snapshot.systemProxy.activeEntries.map { $0.kind.rawValue.uppercased() }.joined(separator: " / ")
                : "整洁"
            LabeledContent("系统代理", value: proxyValue)

            LabeledContent("进程环境") {
                Text(snapshot.envResidue.process.isEmpty ? "整洁" : snapshot.envResidue.process.keys.sorted().joined(separator: ", "))
                    .font(.callout)
            }
            LabeledContent("launchctl") {
                Text(snapshot.envResidue.launchd.isEmpty ? "整洁" : snapshot.envResidue.launchd.keys.sorted().joined(separator: ", "))
                    .font(.callout)
            }
            if snapshot.proxyAssets.isEmpty {
                LabeledContent("代理资产", value: "整洁")
            } else {
                LabeledContent("代理资产", value: "\(snapshot.proxyAssets.count) 项")
                ForEach(Array(snapshot.proxyAssets.prefix(6))) { asset in
                    LabeledContent(asset.name) {
                        VStack(alignment: .trailing, spacing: 1) {
                            Text(proxyAssetStateText(asset.state))
                                .font(.caption)
                            if let endpoint = asset.endpoint {
                                Text(endpoint)
                                    .font(.caption)
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
                if snapshot.proxyAssets.count > 6 {
                    Text("其余 \(snapshot.proxyAssets.count - 6) 项代理资产")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if let primary = snapshot.primaryTunnel, let includesAll = primary.includesAllNetworks {
                LabeledContent("Include All Networks", value: includesAll ? "启用" : "关闭")
            }

            let loopbackCount = snapshot.listeners.filter { $0.exposure == .loopback }.count
            let exposedCount = snapshot.listeners.filter {
                $0.exposure == .localNetwork || $0.exposure == .allInterfaces
            }.count
            let unknownCount = snapshot.listeners.filter { $0.exposure == .unknown }.count
            LabeledContent("TCP 监听") {
                Text("本机 \(loopbackCount) · 对外 \(exposedCount) · 待确认 \(unknownCount)")
                    .font(.callout)
            }
            let prioritizedListeners = snapshot.listeners.sorted {
                listenerPriority($0) < listenerPriority($1)
            }
            ForEach(Array(prioritizedListeners.prefix(8))) { listener in
                LabeledContent(listener.processName) {
                    Text("\(listener.endpoint) · \(listenerExposureText(listener.exposure))")
                        .font(.caption)
                        .monospacedDigit()
                }
            }
            if snapshot.listeners.count > 8 {
                Text("其余 \(snapshot.listeners.count - 8) 个监听端点")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else {
            Text("本地快照待采集")
                .foregroundStyle(.secondary)
        }
    }

    private var ipLookup: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("IP 查询")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                TextField("IP 地址", text: $vm.lookupInput)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { vm.lookupIP() }
                if vm.lookupRunning {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Button("查询") {
                        vm.lookupIP()
                    }
                }
            }
            if let result = vm.lookupResult {
                Text(ipDescription(result))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if vm.lookupFailed {
                Text("请输入有效 IP，或稍后重试。")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            Text("查询会将所填 IP 发送至 ipapi.co，最长等待 10 秒。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func accessibilitySummary(
        label: String,
        value: String,
        detail: String?,
        severity: StatusRowSeverity
    ) -> String {
        let severityText: String
        switch severity {
        case .normal: severityText = "正常"
        case .attention: severityText = "需要关注"
        case .unavailable: severityText = "不可用"
        }
        return [label, value, detail, severityText].compactMap { $0 }.joined(separator: "，")
    }

    private func ipDescription(_ geo: IPGeo) -> String {
        let location = [geo.city, geo.region, geo.country_name].compactMap { $0 }.joined(separator: ", ")
        return [geo.ip, location.isEmpty ? nil : location, geo.org].compactMap { $0 }.joined(separator: " · ")
    }

    private func listenerExposureText(_ exposure: ListenerExposure) -> String {
        switch exposure {
        case .loopback: return "仅本机"
        case .localNetwork: return "指定接口"
        case .allInterfaces: return "全部接口"
        case .unknown: return "范围待确认"
        }
    }

    private func proxyAssetStateText(_ state: ProxyAssetState) -> String {
        switch state {
        case .active: return "当前生效"
        case .processScoped: return "进程作用域"
        case .dormant: return "休眠配置"
        case .uncertain: return "状态待确认"
        }
    }

    private func listenerPriority(_ listener: LocalListener) -> Int {
        switch listener.exposure {
        case .allInterfaces: return 0
        case .localNetwork: return 1
        case .unknown: return 2
        case .loopback: return 3
        }
    }

    private func overviewSymbol(_ status: OverviewStatus) -> String {
        switch status {
        case .healthy: return "checkmark.circle.fill"
        case .attention: return "exclamationmark.triangle.fill"
        case .offline: return "wifi.slash"
        case .insufficientEvidence: return "questionmark.circle.fill"
        }
    }

    private func overviewColor(_ status: OverviewStatus) -> Color {
        switch status {
        case .healthy: return .green
        case .attention: return .orange
        case .offline: return .red
        case .insufficientEvidence: return .secondary
        }
    }

    private func rowSymbol(_ severity: StatusRowSeverity) -> String {
        switch severity {
        case .normal: return "checkmark.circle.fill"
        case .attention: return "exclamationmark.triangle.fill"
        case .unavailable: return "minus.circle"
        }
    }

    private func rowColor(_ severity: StatusRowSeverity) -> Color {
        switch severity {
        case .normal: return .green
        case .attention: return .orange
        case .unavailable: return .secondary
        }
    }

    private func probeDisplay(_ outcome: ProbeOutcome) -> (text: String, symbol: String, color: Color) {
        switch outcome {
        case .success:
            return ("成功", "checkmark.circle.fill", .green)
        case .redirected:
            return ("可达 · 已重定向", "arrow.turn.down.right", .green)
        case .regionRestricted:
            return ("区域限制", "exclamationmark.triangle.fill", .orange)
        case .authenticationRequired:
            return ("可达 · 需要认证", "lock.fill", .green)
        case .accessRestricted:
            return ("可达 · 访问受限", "hand.raised.fill", .orange)
        case .endpointMismatch:
            return ("可达 · 端点需核对", "questionmark.circle.fill", .orange)
        case .rateLimited:
            return ("可达 · 已限流", "clock.badge.exclamationmark", .orange)
        case .upstreamError:
            return ("上游错误", "server.rack", .red)
        case .clientError:
            return ("客户端请求错误", "exclamationmark.circle.fill", .orange)
        case .unexpectedHTTPStatus:
            return ("HTTP 状态异常", "questionmark.circle.fill", .orange)
        case .dnsFailure:
            return ("DNS 失败", "network.slash", .red)
        case .timeout:
            return ("连接超时", "clock.badge.exclamationmark", .red)
        case .connectionRefused:
            return ("连接被拒绝", "xmark.circle.fill", .red)
        case .tlsFailure:
            return ("TLS 失败", "lock.trianglebadge.exclamationmark", .red)
        case .connectionLost:
            return ("连接中断", "bolt.horizontal.circle.fill", .red)
        case .offline:
            return ("网络不可达", "wifi.slash", .red)
        case .cancelled:
            return ("已取消", "minus.circle", .secondary)
        case .transportFailure:
            return ("传输失败", "xmark.circle.fill", .red)
        }
    }

    private func telemetryProbeDisplay(
        _ result: TargetProbeResult
    ) -> (text: String, symbol: String, color: Color) {
        if case .cancelled = result.outcome {
            return ("已取消", "minus.circle", .secondary)
        }
        if case .offline = result.outcome {
            return ("网络基线不可用", "wifi.slash", .secondary)
        }
        if result.expectationSatisfied {
            let stage: String
            switch result.outcome {
            case .dnsFailure: stage = "DNS"
            case .timeout: stage = "连接丢弃"
            case .connectionRefused: stage = "连接拒绝"
            case .tlsFailure: stage = "TLS"
            case .connectionLost: stage = "连接中断"
            case .transportFailure: stage = "传输层"
            default: stage = "网络层"
            }
            return ("\(stage)失败 · 符合拒绝策略", "checkmark.shield.fill", .green)
        }
        return ("仍可达 · 策略需核对", "exclamationmark.shield.fill", .orange)
    }
}

// MARK: - Diagnostics consent

private struct DiagnosticsConsentView: View {
    @State private var hideFutureExplanation = false
    @State private var endpointsExpanded = false
    let onCancel: () -> Void
    let onStart: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("运行网络诊断", systemImage: "waveform.path.ecg")
                .font(.title3.weight(.semibold))

            Text("本次将访问 5 个核心服务和 2 个遥测拒绝端点。每项使用最小 HEAD 请求，远程服务会看到当前出口 IP、请求目标与请求时间，全部任务会在 10 秒内收口。")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            DisclosureGroup(isExpanded: $endpointsExpanded) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        endpointGroup(
                            title: "核心服务 · 预期可达",
                            urls: ProbeTarget.serviceTargets.map { $0.url.absoluteString }
                        )

                        endpointGroup(
                            title: "遥测拒绝 · 预期传输失败",
                            urls: ProbeTarget.telemetryTargets.map { $0.url.absoluteString }
                        )
                        Text("旧版 8 项平铺清单包含 code.claude.com。当前固定清单由 5 个核心服务可达性断言与 2 个遥测拒绝断言组成；Claude Code 无独立策略断言。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxHeight: 160)
                .padding(.top, 8)
            } label: {
                Text("查看 7 个固定端点")
                    .font(.callout.weight(.medium))
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Toggle("以后直接开始网络诊断", isOn: $hideFutureExplanation)
                Text("启用后，后续点击会直接运行同一组 7 个端点；“辅助配置”可恢复本说明。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Spacer()
                Button("取消", role: .cancel, action: onCancel)
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)
                Button("开始诊断") {
                    onStart(hideFutureExplanation)
                }
                .buttonStyle(.bordered)
                .fontWeight(.semibold)
            }
        }
        .padding(20)
        .frame(
            width: 440,
            height: endpointsExpanded ? 470 : 300,
            alignment: .topLeading
        )
        .animation(.snappy(duration: 0.22), value: endpointsExpanded)
    }

    private func endpointGroup(title: String, urls: [String]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.headline)
            ForEach(urls, id: \.self) { url in
                Text(url)
                    .font(.caption)
                    .monospaced()
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
            }
        }
    }
}

// MARK: - App delegate

#if DEBUG
private struct GlassPreviewBackdrop: View {
    private let bands: [(Color, String)] = [
        (Color(red: 0.04, green: 0.27, blue: 0.92), "BLUE"),
        (Color(red: 0.96, green: 0.29, blue: 0.08), "ORANGE"),
        (.white, "WHITE"),
        (.black, "BLACK"),
        (Color(red: 0.50, green: 0.12, blue: 0.80), "VIOLET"),
        (Color(red: 0.00, green: 0.62, blue: 0.72), "CYAN"),
    ]

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(bands.enumerated()), id: \.offset) { _, band in
                ZStack {
                    band.0
                    VStack(spacing: 18) {
                        Image(systemName: "macwindow.on.rectangle")
                            .font(.system(size: 34, weight: .medium))
                        Text(band.1)
                            .font(.system(size: 21, weight: .bold, design: .rounded))
                        ForEach(0..<7, id: \.self) { index in
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(.white.opacity(index.isMultiple(of: 2) ? 0.72 : 0.32))
                                .frame(height: 28)
                                .padding(.horizontal, 12)
                        }
                    }
                    .foregroundStyle(.white)
                }
            }
        }
        .overlay(alignment: .topLeading) {
            Text("下层应用 · 毛玻璃可见性基准")
                .font(.title2.weight(.semibold))
                .foregroundStyle(.white)
                .padding(24)
        }
        .accessibilityHidden(true)
    }
}

private extension EgressSnapshot {
    static var visualFixture: EgressSnapshot {
        EgressSnapshot(
            capturedAt: Date(timeIntervalSince1970: 1_788_000_000),
            observations: [
                EgressSourceObservation(
                    id: "ipapi-ipv4",
                    name: "ipapi.co",
                    requestedFamily: .ipv4,
                    ip: "203.0.113.24",
                    remoteAddress: "198.18.0.8"
                ),
                EgressSourceObservation(
                    id: "ipify-ipv4",
                    name: "api.ipify.org",
                    requestedFamily: .ipv4,
                    ip: "203.0.113.24",
                    remoteAddress: "198.18.0.9"
                ),
                EgressSourceObservation(
                    id: "ipapi-ipv6",
                    name: "ipapi.co",
                    requestedFamily: .ipv6,
                    ip: "2001:db8:24::1",
                    remoteAddress: "::ffff:198.18.0.8"
                ),
                EgressSourceObservation(
                    id: "ipify-ipv6",
                    name: "api.ipify.org",
                    requestedFamily: .ipv6,
                    ip: "2001:db8:24::1",
                    remoteAddress: "::ffff:198.18.0.9"
                ),
            ],
            consensusIP: nil,
            isConsistent: false,
            geo: IPGeo(
                ip: "203.0.113.24",
                city: "Los Angeles",
                region: "California",
                country_name: "United States",
                org: "Visual QA Network",
                timezone: "America/Los_Angeles"
            )
        )
    }
}

@MainActor
private final class GlassPreviewBackdropWindow: NSWindow {
    let panelAnchor = NSButton(title: "原生面板锚点", target: nil, action: nil)

    init() {
        super.init(
            contentRect: NSRect(origin: .zero, size: NSSize(width: 960, height: 680)),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        title = "Proxy Pulse Native Panel QA"
        titlebarAppearsTransparent = true
        isReleasedWhenClosed = false
        let canvas = NSView()
        let backdrop = NSHostingView(rootView: GlassPreviewBackdrop())
        backdrop.translatesAutoresizingMaskIntoConstraints = false
        panelAnchor.translatesAutoresizingMaskIntoConstraints = false
        panelAnchor.bezelStyle = .glass
        canvas.addSubview(backdrop)
        canvas.addSubview(panelAnchor)
        NSLayoutConstraint.activate([
            backdrop.topAnchor.constraint(equalTo: canvas.topAnchor),
            backdrop.trailingAnchor.constraint(equalTo: canvas.trailingAnchor),
            backdrop.bottomAnchor.constraint(equalTo: canvas.bottomAnchor),
            backdrop.leadingAnchor.constraint(equalTo: canvas.leadingAnchor),
            panelAnchor.centerXAnchor.constraint(equalTo: canvas.centerXAnchor),
            panelAnchor.topAnchor.constraint(equalTo: canvas.topAnchor, constant: 36),
        ])
        contentView = canvas
        if let visibleFrame = NSScreen.main?.visibleFrame {
            setFrame(visibleFrame.insetBy(dx: 24, dy: 24), display: false)
        } else {
            center()
        }
    }
}
#endif

@MainActor
private final class ProxyPulsePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class AppDel: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var panel: ProxyPulsePanel!
    private var localEventMonitor: Any?
    private var globalEventMonitor: Any?
#if DEBUG
    private var keepsVisualQAPanelOpen = false
    private var previewBackdropWindow: GlassPreviewBackdropWindow?
#endif

    func applicationDidFinishLaunching(_ notification: Notification) {
#if DEBUG
        let runsVisualQA = ProcessInfo.processInfo.environment["PROXYPULSE_UI_QA"] == "1"
        let runsLiveEgressQA = ProcessInfo.processInfo.environment[
            "PROXYPULSE_UI_QA_LIVE_EGRESS"
        ] == "1"
#else
        let runsVisualQA = false
        let runsLiveEgressQA = false
#endif
#if DEBUG
        keepsVisualQAPanelOpen = runsVisualQA
#endif
        statusItem = NSStatusBar.system.statusItem(withLength: 22)
        if let button = statusItem.button {
            let configuration = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
            button.image = NSImage(
                systemSymbolName: "network",
                accessibilityDescription: "Proxy Pulse"
            )?.withSymbolConfiguration(configuration)
            button.image?.isTemplate = true
            button.target = self
            button.action = #selector(togglePanel)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        #if DEBUG
        let previewPreferences: UserDefaults
        let previewEgress: EgressSnapshot?
        if runsVisualQA {
            let suiteName = "com.user.proxy-pulse.visualqa.preferences"
            previewPreferences = UserDefaults(suiteName: suiteName) ?? .standard
            previewPreferences.removePersistentDomain(forName: suiteName)
            previewEgress = runsLiveEgressQA ? nil : .visualFixture
        } else {
            previewPreferences = .standard
            previewEgress = nil
        }
        #else
        let previewPreferences = UserDefaults.standard
        let previewEgress: EgressSnapshot? = nil
        #endif

        let content = ContentView(
            remoteDiagnosticsEnabled: !runsVisualQA,
            egressIdentityEnabled: !runsVisualQA || runsLiveEgressQA,
            preferences: previewPreferences,
            previewEgress: previewEgress
        )
        .overlay(
            RoundedRectangle(cornerRadius: PanelMetrics.cornerRadius, style: .continuous)
                .strokeBorder(
                    Color(nsColor: NSColor(name: nil) { appearance in
                        let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                        return isDark
                            ? NSColor(calibratedWhite: 1.0, alpha: 0.22)
                            : NSColor(calibratedWhite: 0.0, alpha: 0.14)
                    }),
                    lineWidth: 0.8
                )
                .allowsHitTesting(false)
        )
        let hostingView = NSHostingView(rootView: content)
        hostingView.frame = NSRect(origin: .zero, size: PanelMetrics.size)
        hostingView.autoresizingMask = [.width, .height]
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        hostingView.layer?.cornerRadius = PanelMetrics.cornerRadius
        hostingView.layer?.cornerCurve = .continuous

        let glassView = NSGlassEffectView(
            frame: NSRect(origin: .zero, size: PanelMetrics.size)
        )
        glassView.autoresizingMask = [.width, .height]
        glassView.style = .regular
        glassView.cornerRadius = PanelMetrics.cornerRadius
        glassView.tintColor = NSColor(name: nil) { appearance in
            let match = appearance.bestMatch(from: [.aqua, .darkAqua])
            if match == .darkAqua {
                return NSColor(deviceWhite: 0.50, alpha: 0.06)
            }
            return NSColor(deviceWhite: 1.00, alpha: 0.14)
        }
        glassView.contentView = hostingView

        let panel = ProxyPulsePanel(
            contentRect: NSRect(origin: .zero, size: PanelMetrics.size),
            styleMask: [.borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.title = "Proxy Pulse"
        panel.setContentSize(PanelMetrics.size)
        panel.contentView = glassView
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .utilityWindow
        panel.level = .popUpMenu
        panel.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .ignoresCycle,
            .transient,
        ]
        self.panel = panel

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(displayContextDidChange),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(displayContextDidChange),
            name: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil
        )
#if DEBUG
        if runsVisualQA {
            showUIPreview()
        }
#endif
    }

    @objc private func togglePanel(_ sender: NSStatusBarButton) {
        if NSApp.currentEvent?.type == .rightMouseUp {
            guard !panelHasAttachedSheet else { return }
            hidePanel()
            showMenu()
            return
        }

        if panel.isVisible {
            hidePanel()
        } else {
            showPanel(relativeTo: sender)
        }
    }

    private func showPanel(relativeTo sender: NSView) {
        positionPanel(relativeTo: sender)
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
        statusItem.button?.highlight(true)
#if DEBUG
        if !keepsVisualQAPanelOpen {
            startDismissMonitors()
        }
#else
        startDismissMonitors()
#endif
        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: .proxyPulsePanelDidShow,
                object: nil
            )
        }
    }

    private func hidePanel() {
        guard panel.isVisible, !panelHasAttachedSheet else { return }
        panel.orderOut(nil)
        statusItem.button?.highlight(false)
        stopDismissMonitors()
    }

    private func positionPanel(relativeTo sender: NSView) {
        guard let anchorWindow = sender.window else { return }
        let anchorInWindow = sender.convert(sender.bounds, to: nil)
        let anchorFrame = anchorWindow.convertToScreen(anchorInWindow)
        guard let screen = anchorWindow.screen ?? NSScreen.screens.first(where: {
            $0.frame.intersects(anchorFrame)
        }) else { return }

        let visibleFrame = screen.visibleFrame
        let horizontalInset: CGFloat = 8
        let bottomInset: CGFloat = 8
        let gap: CGFloat = 0
        let proposedX = anchorFrame.midX - PanelMetrics.size.width / 2
        let x = min(
            max(proposedX, visibleFrame.minX + horizontalInset),
            visibleFrame.maxX - PanelMetrics.size.width - horizontalInset
        )
        let proposedY = anchorFrame.minY - PanelMetrics.size.height - gap
        let y = min(
            max(proposedY, visibleFrame.minY + bottomInset),
            visibleFrame.maxY - PanelMetrics.size.height
        )
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }

    private var panelHasAttachedSheet: Bool {
        panel.attachedSheet != nil
    }

    private func startDismissMonitors() {
        stopDismissMonitors()

        localEventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown]
        ) { [weak self] event in
            guard let self else { return event }
            if event.type == .keyDown, event.keyCode == 53, !panelHasAttachedSheet {
                hidePanel()
                return nil
            }
            guard event.type != .keyDown, !panelHasAttachedSheet else { return event }
            let window = event.window
            if window === panel || window === statusItem.button?.window {
                return event
            }
            hidePanel()
            return event
        }

        globalEventMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            Task { @MainActor in
                self?.hidePanel()
            }
        }
    }

    private func stopDismissMonitors() {
        if let localEventMonitor {
            NSEvent.removeMonitor(localEventMonitor)
            self.localEventMonitor = nil
        }
        if let globalEventMonitor {
            NSEvent.removeMonitor(globalEventMonitor)
            self.globalEventMonitor = nil
        }
    }

    @objc private func displayContextDidChange() {
        hidePanel()
    }

    private func showMenu() {
        let menu = NSMenu()
        menu.addItem(
            withTitle: "退出 Proxy Pulse",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        DispatchQueue.main.async { [weak self] in
            self?.statusItem.menu = nil
        }
    }

#if DEBUG
    private func showUIPreview() {
        let appearanceName = ProcessInfo.processInfo.environment["PROXYPULSE_UI_APPEARANCE"]
        NSApp.appearance = NSAppearance(
            named: appearanceName == "dark" ? .darkAqua : .aqua
        )
        let backdrop = GlassPreviewBackdropWindow()
        previewBackdropWindow = backdrop
        backdrop.panelAnchor.target = self
        backdrop.panelAnchor.action = #selector(showPreviewPanel(_:))
        backdrop.makeKeyAndOrderFront(nil)
        NSApp.activate()
        guard ProcessInfo.processInfo.environment["PROXYPULSE_UI_BACKDROP_ONLY"] != "1" else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self, weak backdrop] in
            guard let self, let backdrop else { return }
            self.showPreviewPanel(backdrop.panelAnchor)
        }
    }

    @objc private func showPreviewPanel(_ sender: NSButton) {
        if panel.isVisible {
            hidePanel()
        } else {
            showPanel(relativeTo: sender)
        }
    }
#endif

    func applicationWillTerminate(_ notification: Notification) {
        stopDismissMonitors()
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

}

// MARK: - Main

@main
@MainActor
private enum ProxyPulseMain {
    private static let delegate = AppDel()

    static func main() {
        let app = NSApplication.shared
        app.delegate = delegate
#if DEBUG
        let runsUIPreview = ProcessInfo.processInfo.environment["PROXYPULSE_UI_QA"] == "1"
        app.setActivationPolicy(runsUIPreview ? .regular : .accessory)
#else
        app.setActivationPolicy(.accessory)
#endif
        app.run()
    }
}
