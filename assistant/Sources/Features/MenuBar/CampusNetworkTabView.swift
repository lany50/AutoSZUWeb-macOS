import AppKit
import SwiftUI

/// 校园网模块：在同一枚校徽图标下查看认证状态、触发认证/诊断、改账号密码。
/// 认证逻辑全部由嵌入的 AutoSZUWeb 内核负责，这里只做展示与控制。
struct CampusNetworkTabView: View {
    @Bindable var network: CampusNetworkController

    @State private var showsEvents = false
    @State private var isEditingAccount = false
    @State private var accountInput = ""
    @State private var passwordInput = ""
    @State private var saveMessage: String?
    @State private var workspaceVisible = false

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if network.ownership != .managed {
                        onboarding
                    } else {
                    statusCard
                    actionRow
                    if let message = network.authMessage {
                        Text(message).font(.callout).textSelection(.enabled)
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
        let snapshot = network.snapshot
        return SZUCard(padding: 16) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(stateColor)
                        .frame(width: 8, height: 8)
                    Text(network.statusTitle)
                        .font(SZUTheme.heading)
                    Spacer()
                    if !network.engineVersion.isEmpty {
                        Text("内核 \(network.engineVersion)")
                            .font(SZUTheme.supporting)
                            .foregroundStyle(SZUTheme.supportingText)
                            .monospacedDigit()
                    }
                }

                Group {
                    if workspaceVisible, network.isEngineRunning, snapshot.state == .online, snapshot.nextCheckAt != nil {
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
                    Text("最近认证 \(snapshot.lastAuthTime) · \(snapshot.lastAuthMethod)\(snapshot.lastAuthOK ? " · 已接受" : "")")
                        .font(SZUTheme.supporting)
                        .foregroundStyle(SZUTheme.supportingText)
                } else if !snapshot.retryText.isEmpty {
                    Text(snapshot.retryText)
                        .font(SZUTheme.supporting)
                        .foregroundStyle(SZUTheme.supportingText)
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
        switch network.snapshot.state {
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
                    .disabled(network.isAuthenticating || !network.isEngineRunning || AppRuntime.isIsolated)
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
                            .disabled(network.isAuthenticating || !network.isEngineRunning || AppRuntime.isIsolated)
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
                        }
                    }
                    .buttonStyle(.plain)
                    .font(SZUTheme.reading)
                    .foregroundStyle(SZUTheme.supportingText)
                }

                Text(network.accountHint.isEmpty ? "尚未保存账号" : network.accountHint)
                    .font(SZUTheme.reading)
                    .foregroundStyle(SZUTheme.supportingText)

                if isEditingAccount {
                    TextField("校园网账号（校园卡号）", text: $accountInput)
                        .textFieldStyle(.roundedBorder)
                        .font(SZUTheme.reading)
                    SecureField("校园网密码", text: $passwordInput)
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
                        .disabled(network.isSavingCredentials || AppRuntime.isIsolated)
                    }

                    Text("密码用内核自己的 AES-GCM 存储加密保存，只存在本机。")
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
