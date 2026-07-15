import Cocoa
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

private enum RemoteDiagnosticEvent: Sendable {
    case egress(EgressSnapshot)
    case target(TargetProbeResult)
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
    @Published var egress: EgressSnapshot?
    @Published var probeResults: [String: TargetProbeResult] = [:]
    @Published var showsDiagnosticsConsent = false
    @Published var expectedEgressIPs: [String] = []
    @Published var lookupInput = ""
    @Published var lookupResult: IPGeo?
    @Published var lookupRunning = false
    @Published var lookupFailed = false

    private static let expectedEgressIPKey = "proxyPulse.expectedEgressIP"
    private let detector = NetworkDetector()
    private var localTask: Task<Void, Never>?
    private var diagnosticsTask: Task<Void, Never>?
    private var lookupTask: Task<Void, Never>?
    private var localGeneration = 0
    private var diagnosticsGeneration = 0
    private let remoteDiagnosticsEnabled: Bool
    private var diagnosticsConsentID: UUID?

    init(remoteDiagnosticsEnabled: Bool = true) {
        self.remoteDiagnosticsEnabled = remoteDiagnosticsEnabled
        let saved = UserDefaults.standard.string(forKey: Self.expectedEgressIPKey) ?? ""
        expectedEgressIPs = Self.parseExpectedIPs(saved)
        lookupInput = expectedEgressIPs.first ?? ""
    }

    var localIsLoading: Bool {
        if case .loading = localPhase { return true }
        return false
    }

    var diagnosticsIsRunning: Bool {
        if case .running = diagnosticsPhase { return true }
        return false
    }

    var diagnosticsProgressText: String? {
        guard case .running(let completed, let total) = diagnosticsPhase else { return nil }
        return "正在诊断 \(completed)/\(total)"
    }

    var egressDisplay: DisplayStatus {
        guard let egress else {
            if diagnosticsIsRunning {
                return DisplayStatus(text: "检测中…", detail: nil, severity: .unavailable)
            }
            return DisplayStatus(text: "待验证", detail: "远程诊断由用户显式触发", severity: .unavailable)
        }
        let families = [egress.ipv4, egress.ipv6]
        let observed = families.flatMap { $0.observations.compactMap(\.ip) }
        let inconsistent = families.filter { $0.state == .inconsistent }
        if !inconsistent.isEmpty {
            let labels = inconsistent.map { familyLabel($0.family) }.joined(separator: " / ")
            return DisplayStatus(
                text: "\(labels) 来源分歧",
                detail: observed.joined(separator: " / "),
                severity: .attention
            )
        }
        guard !observed.isEmpty else {
            return DisplayStatus(text: "验证失败", detail: "IPv4 与 IPv6 均无出口结果", severity: .attention)
        }
        if !expectedEgressIPs.isEmpty {
            let mismatches = observed.filter { !expectedEgressIPs.contains($0) }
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
            let otherText = other?.state == .partial ? "已观测" : "无结果"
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
            title: "全量 TUN · 远程诊断需关注",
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

    func setExpectedEgressIPs(_ raw: String) {
        expectedEgressIPs = Self.parseExpectedIPs(raw)
        if expectedEgressIPs.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.expectedEgressIPKey)
        } else {
            UserDefaults.standard.set(expectedEgressIPs.joined(separator: ","), forKey: Self.expectedEgressIPKey)
        }
    }

    func presentDiagnosticsConsent() {
        diagnosticsConsentID = UUID()
        showsDiagnosticsConsent = true
    }

    func cancelDiagnosticsConsent() {
        diagnosticsConsentID = nil
        showsDiagnosticsConsent = false
    }

    func confirmDiagnosticsConsent(expectedEgress raw: String) {
        guard diagnosticsConsentID != nil, showsDiagnosticsConsent else { return }
        diagnosticsConsentID = nil
        showsDiagnosticsConsent = false
        setExpectedEgressIPs(raw)
        startAuthorizedDiagnostics()
    }

    private func startAuthorizedDiagnostics() {
        guard remoteDiagnosticsEnabled else { return }
        diagnosticsTask?.cancel()
        diagnosticsGeneration += 1
        let generation = diagnosticsGeneration
        let targets = ProbeTarget.standard
        let total = targets.count + 4
        probeResults = [:]
        egress = nil
        diagnosticsPhase = .running(completed: 0, total: total)

        diagnosticsTask = Task { [weak self] in
            guard let self else { return }
            await withTaskGroup(of: RemoteDiagnosticEvent.self) { group in
                group.addTask {
                    .egress(await RemoteDiagnosticsService.fetchEgress())
                }
                for target in targets {
                    group.addTask {
                        .target(await RemoteDiagnosticsService.probe(target))
                    }
                }

                var completed = 0
                for await event in group {
                    guard !Task.isCancelled, generation == self.diagnosticsGeneration else {
                        group.cancelAll()
                        return
                    }
                switch event {
                case .egress(let result):
                    self.egress = result
                    completed += 4
                    case .target(let result):
                        self.probeResults[result.id] = result
                        completed += 1
                    }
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

    private static func parseExpectedIPs(_ raw: String) -> [String] {
        let separators = CharacterSet(charactersIn: ",;\n\t ")
        var seen = Set<String>()
        return raw.components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}

// MARK: - Content view

private struct ContentView: View {
    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var vm: VM
    @State private var advancedExpanded = false
    @State private var auxiliaryExpanded = false
    @State private var evidenceExpanded = false
    @State private var expectedEgressDraft = ""

    init(remoteDiagnosticsEnabled: Bool = true) {
        _vm = StateObject(
            wrappedValue: VM(remoteDiagnosticsEnabled: remoteDiagnosticsEnabled)
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
                .opacity(0.55)
            ScrollView(.vertical) {
                LazyVStack(spacing: 12) {
                    overview
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    networkPathSection
                    actionBar
                    detailSections
                }
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 14)
            }
            .scrollIndicators(.automatic)
        }
        .frame(width: 384, height: 520)
        .background(readabilityWash)
        .foregroundStyle(.primary)
        .sheet(isPresented: $vm.showsDiagnosticsConsent) {
            DiagnosticsConsentView(
                expectedEgressDraft: $expectedEgressDraft,
                onCancel: { vm.cancelDiagnosticsConsent() },
                onStart: {
                    vm.confirmDiagnosticsConsent(expectedEgress: expectedEgressDraft)
                }
            )
        }
        .task {
            if case .idle = vm.localPhase {
                vm.refreshLocalSnapshot()
            }
        }
    }

    private var readabilityWash: Color {
        Color(nsColor: .windowBackgroundColor)
            .opacity(colorScheme == .dark ? 0.18 : 0.30)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Label("Proxy Pulse", systemImage: "network")
                .font(.headline)
            Spacer()
            if vm.localIsLoading {
                ProgressView()
                    .controlSize(.small)
            }
            Button {
                vm.refreshLocalSnapshot()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .frame(width: 14, height: 14)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .controlSize(.small)
            .help("刷新本地网络快照")
            .accessibilityLabel("刷新本地网络快照")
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
                        .foregroundStyle(.primary)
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
            sectionTitle("网络路径")
            ForEach(Array(primaryPathRows.enumerated()), id: \.element.id) { index, row in
                if index > 0 {
                    hairline
                }
                statusRow(row)
            }
            if !primaryPathRows.isEmpty {
                hairline
            }
            egressRow
            hairline
            displayStatusRow(label: "核心服务", status: vm.serviceDisplay)
            hairline
            displayStatusRow(label: "遥测拒绝", status: vm.telemetryDisplay)
        }
    }

    private func statusRow(_ row: NetworkStatusRow) -> some View {
        LabeledContent {
            HStack(spacing: 5) {
                VStack(alignment: .trailing, spacing: 2) {
                    Text(row.value)
                        .monospacedDigit()
                    if let detail = row.detail {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.primary)
                    }
                }
                Image(systemName: rowSymbol(row.severity))
                    .foregroundStyle(rowColor(row.severity))
                    .accessibilityHidden(true)
            }
        } label: {
            Text(row.label)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilitySummary(
            label: row.label,
            value: row.value,
            detail: row.detail,
            severity: row.severity
        ))
        .font(.callout)
        .padding(.vertical, 8)
        .frame(minHeight: 36)
    }

    private var egressRow: some View {
        displayStatusRow(label: "出口身份", status: vm.egressDisplay)
    }

    private func displayStatusRow(label: String, status: DisplayStatus) -> some View {
        LabeledContent {
            HStack(spacing: 5) {
                VStack(alignment: .trailing, spacing: 2) {
                    Text(status.text)
                        .monospacedDigit()
                    if let detail = status.detail {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.trailing)
                    }
                }
                Image(systemName: rowSymbol(status.severity))
                    .foregroundStyle(rowColor(status.severity))
                    .accessibilityHidden(true)
            }
        } label: {
            Text(label)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilitySummary(
            label: label,
            value: status.text,
            detail: status.detail,
            severity: status.severity
        ))
        .font(.callout)
        .padding(.vertical, 8)
        .frame(minHeight: 36)
    }

    private var detailSections: some View {
        VStack(spacing: 0) {
            disclosureHeader(
                title: "高级诊断",
                systemImage: "waveform.path.ecg",
                isExpanded: advancedExpanded,
                detail: "4 出口请求 · 5 核心服务 · 2 遥测拒绝"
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

    private var actionBar: some View {
        HStack(spacing: 10) {
            if let capturedAt = vm.snapshot?.capturedAt {
                Text("更新 \(capturedAt.formatted(date: .omitted, time: .shortened))")
                    .font(.caption)
                    .foregroundStyle(.primary.opacity(0.74))
            }
            Spacer(minLength: 8)
            diagnosticsAction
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
        } else {
            Button {
                expectedEgressDraft = vm.expectedEgressIPs.joined(separator: ", ")
                vm.presentDiagnosticsConsent()
            } label: {
                Label("网络诊断…", systemImage: "waveform.path.ecg")
            }
            .buttonStyle(.glassProminent)
            .controlSize(.small)
            .accessibilityLabel("运行网络诊断")
        }
    }

    @ViewBuilder
    private var advancedDiagnostics: some View {
        if let egress = vm.egress {
            Text("出口来源（沿用 GitHub 旧版 URL）")
                .font(.caption)
                .foregroundStyle(.primary)
            Text("来源 URL 固定；公网出口取自服务响应体。TUN 连接目标由 DNS/CDN 与 Fake-IP 映射动态分配，因此可能变化。")
                .font(.caption)
                .foregroundStyle(.primary)
            ForEach([egress.ipv4, egress.ipv6]) { family in
                LabeledContent(family.family == .ipv4 ? "IPv4" : "IPv6") {
                    Text(egressStateText(family))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(family.observations) { observation in
                    LabeledContent {
                        VStack(alignment: .trailing, spacing: 1) {
                            if let ip = observation.ip {
                                Text("公网出口 \(ip)")
                                    .font(.callout)
                                    .monospacedDigit()
                            } else {
                                Text(observation.error ?? "无结果")
                                    .font(.callout)
                            }
                            if let remoteAddress = observation.remoteAddress {
                                Text("\(transportAddressLabel(remoteAddress)) \(remoteAddress)")
                                    .font(.caption)
                                    .monospacedDigit()
                                    .foregroundStyle(.primary)
                            }
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(observation.name)
                                .font(.callout)
                            if let sourceURL = egressSourceURL(observation) {
                                Text(sourceURL)
                                    .font(.caption)
                                    .foregroundStyle(.primary)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }
            }
            if let geo = egress.geo {
                Text("出口资料")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
                let location = [geo.city, geo.region, geo.country_name]
                    .compactMap { $0 }
                    .joined(separator: ", ")
                if !location.isEmpty {
                    LabeledContent("位置", value: location)
                }
                if let organization = geo.org {
                    LabeledContent("网络", value: organization)
                }
                if let timezone = geo.timezone {
                    LabeledContent("IP 时区", value: timezone)
                }
            }
        } else {
            Text("运行网络诊断后显示出口与目标结果。")
                .font(.callout)
                .foregroundStyle(.secondary)
        }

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
            .textCase(.uppercase)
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
        return "\(snapshot.secondaryTunnels.count) TUN · \(snapshot.proxyAssets.count) 资产 · \(snapshot.listeners.count) 监听"
    }

    @ViewBuilder
    private var auxiliaryConfiguration: some View {
        if let snapshot = vm.snapshot {
            if snapshot.secondaryTunnels.isEmpty {
                LabeledContent("辅助 TUN", value: "无")
            } else {
                ForEach(snapshot.secondaryTunnels) { tunnel in
                    LabeledContent(tunnel.name) {
                        Text(tunnel.interfaceName ?? "接口未公开")
                            .monospacedDigit()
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
    @Binding var expectedEgressDraft: String
    let onCancel: () -> Void
    let onStart: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("运行网络诊断", systemImage: "waveform.path.ecg")
                .font(.title3.weight(.semibold))

            Text("本次包含 4 个出口请求、5 个核心服务探针和 2 个遥测拒绝断言。远程服务会看到当前出口 IP、请求目标和请求时间，全部任务会在 10 秒内收口。")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    endpointGroup(
                        title: "出口来源 · 两来源 × IPv4/IPv6",
                        urls: RemoteDiagnosticsService.egressSources.map { $0.url.absoluteString }
                    )
                    Text("GitHub 旧版由 ipapi 主请求、ipify 失败回退；当前沿用两条精确 URL，并让每条来源分别验证 IPv4 与 IPv6。")
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)

                    endpointGroup(
                        title: "核心服务 · 预期可达",
                        urls: ProbeTarget.serviceTargets.map { $0.url.absoluteString }
                    )

                    endpointGroup(
                        title: "遥测拒绝 · 预期传输失败",
                        urls: ProbeTarget.telemetryTargets.map { $0.url.absoluteString }
                    )
                    Text("旧版将 8 个域名平铺为可达性探针，因此曾包含 code.claude.com。当前契约拆分为 5 个核心服务可达性断言与 2 个遥测拒绝断言，Claude Code 条目随之移除。Statsig 与 Sentry 只执行最小 HEAD 请求；HTTP 可达会标记为需要核对。")
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)

                    Divider()

                    VStack(alignment: .leading, spacing: 6) {
                        Text("允许的出口 IP")
                            .font(.headline)
                        TextField("可填写多个 IP，以逗号分隔", text: $expectedEgressDraft)
                            .textFieldStyle(.roundedBorder)
                        Text("留空时记录出口；填写后校验出口策略。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            HStack {
                Spacer()
                Button("取消", role: .cancel, action: onCancel)
                    .buttonStyle(.glass)
                    .keyboardShortcut(.cancelAction)
                Button("开始诊断", action: onStart)
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460, height: 560)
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
                            RoundedRectangle(cornerRadius: 8)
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

@MainActor
private final class GlassPreviewBackdropWindow: NSWindow {
    let popoverAnchor = NSButton(title: "原生菜单锚点", target: nil, action: nil)

    init() {
        super.init(
            contentRect: NSRect(origin: .zero, size: NSSize(width: 960, height: 680)),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        title = "Proxy Pulse Native Popover QA"
        titlebarAppearsTransparent = true
        isReleasedWhenClosed = false
        let canvas = NSView()
        let backdrop = NSHostingView(rootView: GlassPreviewBackdrop())
        backdrop.translatesAutoresizingMaskIntoConstraints = false
        popoverAnchor.translatesAutoresizingMaskIntoConstraints = false
        popoverAnchor.bezelStyle = .glass
        canvas.addSubview(backdrop)
        canvas.addSubview(popoverAnchor)
        NSLayoutConstraint.activate([
            backdrop.topAnchor.constraint(equalTo: canvas.topAnchor),
            backdrop.trailingAnchor.constraint(equalTo: canvas.trailingAnchor),
            backdrop.bottomAnchor.constraint(equalTo: canvas.bottomAnchor),
            backdrop.leadingAnchor.constraint(equalTo: canvas.leadingAnchor),
            popoverAnchor.centerXAnchor.constraint(equalTo: canvas.centerXAnchor),
            popoverAnchor.topAnchor.constraint(equalTo: canvas.topAnchor, constant: 36),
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
private final class AppDel: NSObject, NSApplicationDelegate {
    private static let popoverSize = NSSize(width: 384, height: 520)

    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
#if DEBUG
    private var previewBackdropWindow: GlassPreviewBackdropWindow?
#endif

    func applicationDidFinishLaunching(_ notification: Notification) {
#if DEBUG
        let runsVisualQA = ProcessInfo.processInfo.environment["PROXYPULSE_UI_QA"] == "1"
#else
        let runsVisualQA = false
#endif
        statusItem = NSStatusBar.system.statusItem(withLength: 22)
        if let button = statusItem.button {
            let configuration = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
            button.image = NSImage(
                systemSymbolName: "network",
                accessibilityDescription: "Proxy Pulse"
            )?.withSymbolConfiguration(configuration)
            button.image?.isTemplate = true
            button.action = #selector(togglePopover)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        let popover = NSPopover()
        popover.contentViewController = NSHostingController(
            rootView: ContentView(remoteDiagnosticsEnabled: !runsVisualQA)
        )
        popover.contentSize = Self.popoverSize
        popover.behavior = .transient
        popover.animates = true
        self.popover = popover
#if DEBUG
        if runsVisualQA {
            popover.behavior = .applicationDefined
            showUIPreview()
        }
#endif
    }

    @objc private func togglePopover(_ sender: NSStatusBarButton) {
        if NSApp.currentEvent?.type == .rightMouseUp {
            guard !popoverHasAttachedSheet else { return }
            if popover.isShown {
                popover.close()
            }
            showMenu()
            return
        }

        if popover.isShown {
            guard !popoverHasAttachedSheet else { return }
            popover.performClose(sender)
        } else {
            popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
        }
    }

    private var popoverHasAttachedSheet: Bool {
        popover.contentViewController?.view.window?.attachedSheet != nil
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
        backdrop.popoverAnchor.target = self
        backdrop.popoverAnchor.action = #selector(showPreviewPopover(_:))
        backdrop.makeKeyAndOrderFront(nil)
        NSApp.activate()
        guard ProcessInfo.processInfo.environment["PROXYPULSE_UI_BACKDROP_ONLY"] != "1" else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self, weak backdrop] in
            guard let self, let backdrop else { return }
            self.showPreviewPopover(backdrop.popoverAnchor)
        }
    }

    @objc private func showPreviewPopover(_ sender: NSButton) {
        if popover.isShown {
            popover.performClose(sender)
        } else {
            popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
        }
    }
#endif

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
