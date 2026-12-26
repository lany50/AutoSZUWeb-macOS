import AppKit
import SwiftUI

/// 校园网模块：在同一枚校徽图标下查看认证状态、触发认证/诊断、改账号密码。
/// 认证逻辑全部由嵌入的 AutoSZUWeb 内核负责，这里只做展示与控制。
struct CampusNetworkTabView: View {
    @Bindable var network: CampusNetworkController
    let auth: AuthenticationManager

    @State private var showsEvents = false
    @State private var isEditingAccount = false
    @State private var accountInput = ""
    @State private var passwordInput = ""
    @State private var saveMessage: String?
    @State private var workspaceVisible = false
    @State private var report: ReportPreview?
    @State private var showsWakeSummary = false
    @State private var comparison = CampusPasswordComparison.unavailable
    @State private var confirmSync = false
    @State private var syncFailed = false
    @State private var checkedRevision: PasswordRevision?

    private struct PasswordRevision: Equatable {
        let eligible: Bool
        let identity: UInt64
        let engine: UInt64
    }

    private var passwordRevision: PasswordRevision {
        PasswordRevision(eligible: network.ownership == .managed && network.credentialsSaved &&
                            network.isEngineRunning && auth.hasSavedCredentials && !AppRuntime.isIsolated,
                         identity: auth.credentialRevision, engine: network.configRevision)
    }

    private func checkPassword(apply: Bool) async {
        let revision = passwordRevision
        guard revision.eligible, !apply || (checkedRevision == revision && comparison == .differs) else { return }
        let result = await network.compareCampusPassword(with: auth, apply: apply)
        guard !Task.isCancelled, revision == passwordRevision else { return }
        checkedRevision = revision
        syncFailed = apply && result == .unavailable
        if !syncFailed { comparison = result }
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if network.ownership != .managed {
                        onboarding
                    } else {
                    statusCard
                    actionRow
                    recoverySummary
                    if let check = network.lastManualCheck {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("上次手动检查 · \(check.completedAt.formatted(date: .abbreviated, time: .standard))")
                                .font(SZUTheme.supporting.weight(.semibold))
                                .foregroundStyle(SZUTheme.supportingText)
                            Text(check.message).font(.callout).textSelection(.enabled)
                        }
                    }
                    if !network.diagnosticLines.isEmpty { diagnosticCard }
                    accountCard
                    if !network.events.isEmpty {
                        DisclosureGroup("最近故障与恢复", isExpanded: $showsEvents) { eventsCard }
                    }
                    }
                }
                .frame(maxWidth: 760, alignment: .leading)
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            SZUFooterBar(updatedAt: network.snapshot.updatedAt, isLoading: network.isDiagnosing || network.isAuthenticating) {
                network.refreshStatus()
            }
        }
        .onAppear {
            workspaceVisible = PinnedWindowController.shared.window?.occlusionState.contains(.visible) == true
        }
        .task(id: passwordRevision) {
            checkedRevision = nil
            comparison = .unavailable
            confirmSync = false
            syncFailed = false
            #if DEBUG
            if AppRuntime.isIsolated, ProcessInfo.processInfo.environment["SZU_PANEL_PREVIEW_DETAIL"] == "1" {
                checkedRevision = passwordRevision
                comparison = .differs
                return
            }
            #endif
            await checkPassword(apply: false)
        }
        .sheet(item: $report) { preview in
            ReportSheet(text: preview.text)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { event in
            guard let window = event.object as? NSWindow, window === PinnedWindowController.shared.window else { return }
            workspaceVisible = window.occlusionState.contains(.visible)
        }
    }

    @ViewBuilder private var onboarding: some View {
        Text(network.statusTitle).font(SZUTheme.heading)
        switch network.ownership {
        case .unconfigured:
            Text("只用预约可以跳过此项。填写并保存校园网账号后，助手才会启动校园网服务，按你保存的设置监测和认证。")
                .foregroundStyle(SZUTheme.supportingText)
            if let error = network.lastError { Text(error).foregroundStyle(.orange) }
            accountCard
        case .offerExisting:
            Text("检测到旧版的校园网设置。启用后沿用原账号和自动认证偏好，无需重新输入密码。深大助手的登录自启可在设置中单独开启。")
                .foregroundStyle(SZUTheme.supportingText)
            Button("启用已有校园网配置") { Task { await network.inspectStartup(acceptExisting: true) } }
                .buttonStyle(.borderedProminent)
        case .conflict(let message):
            Text(message).foregroundStyle(SZUTheme.supportingText)
            DisclosureGroup("怎样从独立版切换") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("如果想保留旧版管理网络，可以继续使用这里的预约功能。准备切换时，旧版支持的终端命令如下。")
                    Text("/Applications/AutoSZUWeb.app/Contents/MacOS/AutoSZUWeb --cli autostart disable")
                    Text("/Applications/AutoSZUWeb.app/Contents/MacOS/AutoSZUWeb --cli resident stop")
                    Text("完成后点「重新检查」并启用已有配置。旧应用与账号数据均会保留。")
                }.font(.callout).textSelection(.enabled)
            }
            Button("重新检查") { Task { await network.inspectStartup() } }
        case .managed: EmptyView()
        }
    }

    // MARK: - 状态

    private var statusCard: some View {
        let snapshot = network.displaySnapshot
        return SZUCard(padding: 16) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(stateColor)
                        .frame(width: 8, height: 8)
                    Text(network.statusTitle)
                        .font(SZUTheme.heading)
                    Spacer()
                    if network.displayEngineVersion != "未知" {
                        Text("内核 \(network.displayEngineVersion)")
                            .font(SZUTheme.supporting)
                            .foregroundStyle(SZUTheme.supportingText)
                            .monospacedDigit()
                    }
                }

                Group {
                    if snapshot.state == .online, let warning = snapshot.automaticLoginWarning {
                        Label {
                            Text(warning).foregroundStyle(.primary)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(SZUTheme.warning())
                        }
                    } else if snapshot.state == .online && network.snapshot.state != .online {
                        Text(snapshot.isRecognizedCampus ? "通过系统网络可上网，直连探测未通过" : snapshot.summary)
                    } else if workspaceVisible, network.isEngineRunning, snapshot.state == .online, snapshot.nextCheckAt != nil {
                        TimelineView(.periodic(from: .now, by: 1)) { tick in
                            Text(snapshot.displaySnapshot(at: tick.date).summary(at: tick.date))
                        }
                    } else {
                        Text(network.isEngineRunning ? snapshot.summary : (network.lastError ?? "正在安装/启动认证内核…"))
                    }
                }
                .font(SZUTheme.reading)
                .foregroundStyle(SZUTheme.supportingText)
                .fixedSize(horizontal: false, vertical: true)

                WrappingFlowLayout(horizontalSpacing: 8, verticalSpacing: 6) {
                    infoChip(snapshot.networkLabel.isEmpty ? "网络识别中" : snapshot.networkLabel)
                    if !snapshot.ip.isEmpty {
                        infoChip(snapshot.ip)
                    }
                    if snapshot.latencyMs >= 0 {
                        infoChip("\(snapshot.latencyMs) ms")
                    }
                }

                if !snapshot.lastAuthTime.isEmpty {
                    Text("最近认证 \(snapshot.lastAuthTime) · \(snapshot.lastAuthMethod)\(snapshot.lastAuthOK ? " · 已接受" : " · 未通过")")
                        .font(SZUTheme.supporting)
                        .foregroundStyle(SZUTheme.supportingText)
                } else if snapshot.state != .online && !snapshot.retryText.isEmpty && snapshot.automaticLoginWarning == nil {
                    Text(snapshot.retryText)
                        .font(SZUTheme.supporting)
                        .foregroundStyle(SZUTheme.supportingText)
                }
                if snapshot.state != .online, let warning = snapshot.automaticLoginWarning {
                    Label {
                        Text(warning)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(SZUTheme.warning())
                    }
                        .font(SZUTheme.supporting.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                }

                if snapshot.isStale(at: Date()) {
                    Text("内核状态已至少 \(Int(CampusNetworkSnapshot.heartbeatTimeout)) 秒未更新")
                        .font(SZUTheme.supporting)
                        .foregroundStyle(SZUTheme.warning())
                }
            }
        }
    }

    private var stateColor: Color {
        guard network.isEngineRunning else { return SZUTheme.neutral() }
        switch network.displaySnapshot.state {
        case .online: return SZUTheme.success()
        case .authenticating: return SZUTheme.accent
        case .offline, .attention: return SZUTheme.danger()
        case .paused, .waiting: return SZUTheme.warning()
        case .unknown: return SZUTheme.neutral()
        }
    }

    private func infoChip(_ text: String) -> some View {
        Text(text)
            .font(SZUTheme.supporting.weight(.semibold))
            .foregroundStyle(SZUTheme.supportingText)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Color.primary.opacity(0.06), in: Capsule())
    }

    // MARK: - 操作

    private var actionRow: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                if network.snapshot.state != .online {
                    Button {
                        Task { await network.authenticateNow() }
                    } label: {
                        Label(network.isAuthenticating ? "认证中…" : "立即认证", systemImage: "wifi")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(network.isAuthenticating || network.isSavingCredentials || !network.isEngineRunning || AppRuntime.isIsolated)
                }
                Button {
                    Task { await network.runDiagnose() }
                } label: {
                    Label(network.isDiagnosing ? "诊断中…" : "诊断网络", systemImage: "stethoscope")
                }
                .disabled(network.isDiagnosing || !network.isEngineRunning || AppRuntime.isIsolated)
                if network.snapshot.state == .online {
                    Menu("更多") {
                        Button("重新认证") { Task { await network.authenticateNow() } }
                            .disabled(network.isAuthenticating || network.isSavingCredentials || !network.isEngineRunning || AppRuntime.isIsolated)
                    }
                    .fixedSize()
                }
                Spacer()
            }

            HStack(spacing: 8) {
                Toggle("自动认证", isOn: Binding(
                    get: { network.snapshot.autoAuth },
                    set: { newValue in Task { await network.setAutoAuth(newValue) } }
                ))
                .toggleStyle(.switch)
                .disabled(AppRuntime.isIsolated)
                .controlSize(.regular)
                .font(SZUTheme.reading)

                Spacer()

                Button("打开认证日志") {
                    if !AppRuntime.isIsolated { NSWorkspace.shared.open(networkLogDirectory) }
                }
                .buttonStyle(.borderless)
                .font(SZUTheme.reading)
                .foregroundStyle(SZUTheme.supportingText)
            }
        }
    }

    private var networkLogDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("AutoSZUWeb/logs", isDirectory: true)
    }

    // MARK: - 诊断

    private var recoverySummary: some View {
        VStack(alignment: .leading, spacing: 8) {
            WrappingFlowLayout(horizontalSpacing: 16, verticalSpacing: 8) {
                Button("预览脱敏报告…") { report = ReportPreview(text: network.supportReport()) }
                Button(showsWakeSummary ? "收起唤醒统计" : "查看唤醒统计") { showsWakeSummary.toggle() }
            }
            .buttonStyle(.link)
            if showsWakeSummary {
                Text(network.wakeHistory.summary)
                    .font(SZUTheme.reading)
                Text("从 Mac 唤醒到内核复查外网可用的时间。仅在这台 Mac 保留最近 20 次校园网记录，超过 90 秒未确认的记录不计入中位数。")
                    .font(SZUTheme.supporting)
                    .foregroundStyle(SZUTheme.supportingText)
                if !network.wakeHistory.samples.isEmpty {
                    Button("清空统计") { network.clearWakeHistory() }
                        .controlSize(.small)
                }
            }
        }
    }

    private struct ReportPreview: Identifiable {
        let id = UUID()
        let text: String
    }

    private struct ReportSheet: View {
        let text: String
        @Environment(\.dismiss) private var dismiss
        @State private var copyResult: String?

        var body: some View {
            VStack(alignment: .leading, spacing: 14) {
                Text("脱敏诊断报告").font(.title2.bold())
                Text("仅复制下方内容，不包含账号、IP、订单、网络名称或原始日志。助手不会上传报告。")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    Text(text)
                        .textSelection(.enabled)
                        .font(.system(.body, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                .frame(height: 240)
                HStack {
                    if let copyResult { Text(copyResult).foregroundStyle(.secondary) }
                    Spacer()
                    Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("复制报告") {
                        NSPasteboard.general.clearContents()
                        copyResult = NSPasteboard.general.setString(text, forType: .string) ? "已复制" : "未能复制，请手动选取文字"
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(AppRuntime.isIsolated)
                }
            }
            .padding(22)
            .frame(width: 440)
        }
    }

    private var diagnosticCard: some View {
        SZUCard(padding: 16) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Label("诊断结果", systemImage: "checklist")
                        .font(SZUTheme.itemTitle)
                    Spacer()
                    Button {
                        network.clearDiagnostics()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(SZUTheme.supportingText)
                    }
                    .buttonStyle(.plain)
                }
                ForEach(Array(network.diagnosticLines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(SZUTheme.supporting)
                        .foregroundStyle(SZUTheme.supportingText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    // MARK: - 账号

    @ViewBuilder private var passwordNotice: some View {
        switch comparison {
        case .differs:
            VStack(alignment: .leading, spacing: 8) {
                Label {
                    Text("校园网密码与统一密码不一致")
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(SZUTheme.warning())
                }
                .font(SZUTheme.reading.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
                Text("卡号相同。若「账号与支付」里保存的是当前统一密码，可用它更新校园网。")
                    .foregroundStyle(SZUTheme.supportingText)
                    .fixedSize(horizontal: false, vertical: true)
                Button("用统一密码更新校园网…") { confirmSync = true }
                    .buttonStyle(.borderedProminent)
                    .disabled(network.isSavingCredentials || network.isAuthenticating || network.snapshot.authInProgress)
                    .confirmationDialog("用本机保存的统一密码更新校园网？", isPresented: $confirmSync) {
                        Button("更新校园网密码") { Task { await checkPassword(apply: true) } }
                        Button("取消", role: .cancel) {}
                    } message: {
                        Text("只替换同一卡号的校园网密码，保留当前连接和自动认证设置。下次登录校园网时会使用新密码。")
                    }
                if syncFailed {
                    Text("未能确认更新。请刷新后再试，或点「修改」手动填写。")
                        .foregroundStyle(SZUTheme.danger())
                }
            }
            .font(SZUTheme.supporting)
        case .matches, .updated:
            Label(comparison == .updated ? "校园网密码已更新，下次认证时生效。" : "与本机保存的统一密码一致",
                  systemImage: "checkmark.circle")
                .font(SZUTheme.supporting)
                .foregroundStyle(SZUTheme.supportingText)
        case .differentCard:
            Text("校园网和预约使用不同卡号，密码分别保存。")
                .font(SZUTheme.supporting)
                .foregroundStyle(SZUTheme.supportingText)
        case .unavailable:
            if passwordRevision.eligible {
                Text("暂时无法核对统一密码，请检查「设置 → 账号与支付」中的校园卡号。")
                    .font(SZUTheme.supporting)
                    .foregroundStyle(SZUTheme.supportingText)
            }
        }
    }

    private var accountCard: some View {
        SZUCard(padding: 16) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("校园网账号", systemImage: "person.badge.key")
                        .font(SZUTheme.itemTitle)
                    Spacer()
                    Button(isEditingAccount ? "收起" : network.credentialsSaved ? "修改" : "填写账号") {
                        withAnimation(.snappy(duration: 0.15)) {
                            isEditingAccount.toggle()
                            saveMessage = nil
                            if !isEditingAccount { passwordInput = "" }
                        }
                    }
                    .buttonStyle(.plain)
                    .font(SZUTheme.reading)
                    .foregroundStyle(SZUTheme.supportingText)
                }

                Text(network.accountHint.isEmpty ? "尚未保存账号" : network.accountHint)
                    .font(SZUTheme.reading)
                    .foregroundStyle(SZUTheme.supportingText)
                if !isEditingAccount, checkedRevision == passwordRevision { passwordNotice }

                if isEditingAccount {
                    TextField("校园网账号（校园卡号）", text: $accountInput)
                        .textFieldStyle(.roundedBorder)
                        .font(SZUTheme.reading)
                    SecureField("统一身份认证密码", text: $passwordInput)
                        .textFieldStyle(.roundedBorder)
                        .font(SZUTheme.reading)

                    HStack {
                        if let saveMessage {
                            Text(saveMessage)
                                .font(SZUTheme.supporting)
                                .foregroundStyle(saveMessage.hasPrefix("已") ? SZUTheme.success() : SZUTheme.danger())
                        }
                        Spacer()
                        Button {
                            Task {
                                if let error = await network.saveCredentials(account: accountInput, password: passwordInput) {
                                    saveMessage = error
                                } else {
                                    saveMessage = "已保存"
                                    passwordInput = ""
                                    isEditingAccount = false
                                }
                            }
                        } label: {
                            if network.isSavingCredentials {
                                ProgressView().controlSize(.regular)
                            } else {
                                Text(network.ownership == .unconfigured ? "保存并启用" : "保存")
                            }
                        }
                        .controlSize(.regular)
                        .szuProminentButton()
                        .disabled(network.isSavingCredentials || network.isAuthenticating ||
                                  network.snapshot.authInProgress || AppRuntime.isIsolated)
                    }

                    Text("请填写校园卡号和统一身份认证密码。校园网密码在本机单独加密保存。")
                        .font(SZUTheme.reading)
                        .foregroundStyle(SZUTheme.supportingText)
                }
            }
        }
    }

    // MARK: - 事件

    private var eventsCard: some View {
        SZUCard(padding: 16) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Label("最近故障与恢复", systemImage: "clock.arrow.circlepath")
                        .font(SZUTheme.itemTitle)
                    Spacer()
                    Button("刷新") { network.loadEvents() }
                        .buttonStyle(.plain)
                        .font(SZUTheme.supporting)
                        .foregroundStyle(SZUTheme.supportingText)
                }
                ForEach(network.events) { event in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(event.title)
                            .font(SZUTheme.supporting)
                            .foregroundStyle(.primary)
                        Text("\(event.time) · \(event.detail)")
                            .font(SZUTheme.supporting)
                            .foregroundStyle(SZUTheme.supportingText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }
}
