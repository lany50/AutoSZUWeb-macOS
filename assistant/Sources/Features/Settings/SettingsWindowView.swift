import AppKit
import SwiftUI

@MainActor
@Observable
final class SettingsNavigation {
    enum Page: String, CaseIterable { case general, accounts, maintenance }
    static let shared = SettingsNavigation()
    var page: Page = .general
}

/// Native macOS settings window (`⌘,`), replacing the cramped in-popover settings tab.
struct SettingsWindowView: View {
    @Bindable var manager: ReservationManager
    private var preferences: SettingsStore { manager.settings }
    @Bindable private var navigation = SettingsNavigation.shared

    @State private var campusCardInput = ""
    @State private var studentIdInput = ""
    @State private var passwordInput = ""
    @State private var didLoadSaved = false
    @State private var isProbingNetwork = false
    @State private var notificationStatus: String?
    @State private var desktopVisible = false
    @State private var hotkeyError = false
    @State private var paymentPasswordInput = ""
    @State private var paymentPasswordStatus: String?
    @State private var showClearConfirm = false

    var body: some View {
        Form {
            switch navigation.page {
            case .general:
                SoftwareUpdateSettings()
                preferenceSection
                refreshSection
            case .accounts:
                accountSection.disabled(AppRuntime.isIsolated)
                paymentSection.disabled(AppRuntime.isIsolated)
            case .maintenance:
                networkSection
                aboutSection
            }
        }
        .formStyle(.grouped)
        .frame(width: 550, height: 540)
        .onAppear(perform: loadSavedCredentials)
    }

    // MARK: - 账号

    private var accountSection: some View {
        Section {
            TextField("校园卡号（图书馆登录）", text: $campusCardInput, prompt: Text("6 位卡号"))
                .textContentType(.username)
            TextField("学号（统一身份认证）", text: $studentIdInput, prompt: Text("如 2023xxxxxx"))
            SecureField("统一密码", text: $passwordInput, prompt: Text("仅保存在本机"))

            HStack(spacing: 10) {
                Button {
                    Task {
                        await manager.saveCredentialsAndAutoLogin(
                            campusCardNumber: campusCardInput,
                            studentId: studentIdInput,
                            password: passwordInput
                        )
                    }
                } label: {
                    HStack(spacing: 6) {
                        if manager.isAutoLoggingIn {
                            ProgressView().controlSize(.mini)
                        }
                        Text(manager.isAutoLoggingIn ? "正在登录…" : "保存并立即登录")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(manager.isAutoLoggingIn || passwordInput.isEmpty
                          || (campusCardInput.isEmpty && studentIdInput.isEmpty))

                if manager.authManager.hasSavedCredentials {
                    Button("清除密码", role: .destructive) {
                        campusCardInput = ""
                        studentIdInput = ""
                        passwordInput = ""
                        manager.clearSavedCredentials()
                    }
                }

                Spacer()

                if manager.authManager.hasSavedCredentials {
                    Label(
                        "已保存 · \(manager.authManager.credentialBackend.displayName)",
                        systemImage: "checkmark.seal.fill"
                    )
                    .font(.caption)
                    .foregroundStyle(Color(nsColor: .systemGreen))
                }
            }

            Toggle("会话失效时自动重新登录", isOn: Binding(
                get: { manager.settings.autoLoginEnabled },
                set: { manager.settings.autoLoginEnabled = $0 }
            ))

            if let issue = manager.authManager.credentialIssue {
                Text(issue)
                    .font(.caption)
                    .foregroundStyle(Color(nsColor: .systemOrange))
            }
            if let message = manager.autoLoginStatusMessage, !message.isEmpty {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(manager.autoLoginHaltedReason == nil ? .secondary : Color(nsColor: .systemRed))
            }

            statusRow(
                title: "图书馆",
                status: manager.authManager.libraryAuthStatus,
                action: { LoginCoordinator.presentLibrary(manager: manager) }
            )
            statusRow(
                title: "体育场馆",
                status: manager.authManager.sportsAuthStatus,
                action: { LoginCoordinator.presentSports(manager: manager) }
            )

            HStack(spacing: 8) {
                Text("企业微信二次验证 / 换机后重新授权")
                    .font(.callout)
                Spacer()
                if manager.needsSecondFactor {
                    Label("需要二次验证", systemImage: "exclamationmark.shield.fill")
                        .font(.caption)
                        .foregroundStyle(Color(nsColor: .systemOrange))
                }
                Button("打开官方登录页") {
                    LoginCoordinator.presentSMSLogin(manager: manager)
                }
                .controlSize(.small)
            }
        } header: {
            Text("账号与自动登录")
        } footer: {
            Text("登录信息加密保存在这台 Mac。校园网密码单独保存，更换统一密码后请到「校园网」核对并更新。")
        }
    }

    private func statusRow(title: String, status: SessionAuthStatus, action: @escaping () -> Void) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(status.displayName)
                .foregroundStyle(status.isSignedIn ? Color(nsColor: .systemGreen) : .secondary)
            Button(status.isSignedIn ? "重登" : "登录", action: action)
                .controlSize(.small)
        }
    }

    // MARK: - 体育支付

    private var paymentSection: some View {
        Section {
            SecureField("校园卡查询密码", text: $paymentPasswordInput)

            HStack {
                if let paymentPasswordStatus {
                    Text(paymentPasswordStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if manager.authManager.hasPaymentPassword {
                    Label("已保存", systemImage: "checkmark.seal.fill")
                        .font(.caption)
                        .foregroundStyle(Color(nsColor: .systemGreen))
                }
                Spacer()
                Button("保存支付密码") {
                    if manager.authManager.savePaymentPassword(paymentPasswordInput) {
                        paymentPasswordStatus = paymentPasswordInput.isEmpty ? "已清除" : "已保存到本机"
                    } else {
                        paymentPasswordStatus = "未保存。请先登录体育场馆或保存预约账号，再重试。"
                    }
                }
                .controlSize(.small)
            }

            Toggle("预约成功后自动打开支付窗口", isOn: Binding(
                get: { manager.settings.autoOpenPaymentAfterBooking },
                set: { manager.settings.autoOpenPaymentAfterBooking = $0 }
            ))

            if let message = manager.paymentStatusMessage {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text("体育场馆支付")
        } footer: {
            Text("验证码由你在学校支付页填写。付款后，助手会核对这笔订单的状态。")
        }
    }

    // MARK: - 偏好

    private var preferenceSection: some View {
        Section("预约偏好") {
            Toggle("图书馆和体育场馆一键预约（单击即提交）", isOn: Binding(
                get: { manager.settings.oneTapBookingEnabled },
                set: { manager.settings.oneTapBookingEnabled = $0 }
            )).help("单击可约场地或时段即提交。学生社区空间在学校页面预约。")

            Picker("图书馆默认时长", selection: Binding(
                get: { manager.settings.defaultBookingMinutes },
                set: { manager.settings.defaultBookingMinutes = $0 }
            )) {
                Text("60 分钟").tag(60)
                Text("90 分钟").tag(90)
                Text("120 分钟").tag(120)
                Text("150 分钟").tag(150)
                Text("180 分钟").tag(180)
            }

            Toggle("图书馆必须满足完整默认时长", isOn: Bindable(preferences).requireFullDuration)
            Toggle("开始前 30 分钟在菜单栏显示倒计时", isOn: Bindable(preferences).showCountdown)
            Toggle("桌面显示今日课程、预约和校园网", isOn: Binding(get: { desktopVisible }, set: { enabled in
                guard let session = manager.workspace, !AppRuntime.isIsolated else { return }
                desktopVisible = enabled
                session.defaults.set(enabled, forKey: DesktopAgenda.preferenceKey)
                DesktopAgenda.shared.setVisible(enabled, session: session)
            })).disabled(AppRuntime.isIsolated)
            Toggle("全局快捷键 ⌥⌘F 打开找空位", isOn: Binding(get: { manager.settings.finderHotkey }, set: { enabled in
                let success = AssistantShortcuts.shared.configureHotkey(enabled: enabled)
                hotkeyError = !success
                manager.settings.finderHotkey = success && enabled
            })).disabled(AppRuntime.isIsolated)
            if hotkeyError { Text("快捷键可能已被占用，请检查其他应用的快捷键。").foregroundStyle(.orange) }
            Picker("默认校区", selection: Binding(
                get: { manager.settings.defaultCampus },
                set: { campus in
                    manager.settings.defaultCampus = campus
                    manager.selectedLibraryCampus = campus
                    manager.selectedSportsCampus = campus
                    manager.selectedLibraryCategoryId = nil
                    if manager.settings.backgroundMode == .full { Task { await manager.refreshAll() } }
                }
            )) {
                ForEach(Campus.allCases) { campus in
                    Text(campus.displayName).tag(campus)
                }
            }

            Picker("打开官网方式", selection: Binding(
                get: { manager.settings.linkOpenBehavior },
                set: { manager.settings.linkOpenBehavior = $0 }
            )) {
                ForEach(LinkOpenBehavior.allCases) { behavior in
                    Text(behavior.displayName).tag(behavior)
                }
            }

            Toggle("图书馆走校外 EZProxy", isOn: Binding(
                get: { manager.settings.useOffCampusLibraryProxy },
                set: { value in
                    manager.settings.useOffCampusLibraryProxy = value
                    if manager.settings.backgroundMode == .full { Task { await manager.refreshLibrary() } }
                }
            ))
        }
    }

    // MARK: - 刷新

    private var backgroundDescription: String {
        switch manager.settings.backgroundMode {
        case .full: "定时更新余量和订单，维持图书馆会话，检查已订阅的空位。"
        case .energySaving: "后台只同步订单和到场提醒，打开预约页面时查询余量。空位轮询暂停。"
        case .networkOnly: "暂停预约后台请求。已安排的通知仍可能送达，变更请手动核对。"
        }
    }

    private var refreshSection: some View {
        Section("刷新与提醒") {
            Picker("后台运行", selection: Binding(get: { manager.settings.backgroundMode }, set: { mode in
                manager.settings.backgroundMode = mode
                Task { await manager.configureBackground() }
            })) {
                ForEach(BackgroundMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented)
            Text(backgroundDescription).font(.callout).foregroundStyle(.secondary)
            Picker("自动刷新", selection: Binding(
                get: { manager.settings.autoRefreshMinutes },
                set: { value in
                    manager.settings.autoRefreshMinutes = value
                    manager.restartAutoRefreshTimer()
                }
            )) {
                Text("仅手动").tag(0)
                Text("每 5 分钟").tag(5)
                Text("每 10 分钟").tag(10)
                Text("每 15 分钟").tag(15)
                Text("每 30 分钟").tag(30)
            }.disabled(manager.settings.backgroundMode == .networkOnly)

            HStack {
                Toggle("预约开始前提醒", isOn: Binding(
                    get: { manager.settings.remindersEnabled },
                    set: { enabled in
                        Task { await manager.setRemindersEnabled(enabled) }
                    }
                ))
                Spacer()
                Button("发送测试通知") {
                    Task {
                        let ok = await manager.notificationManager.sendTestNotification(leadMinutes: manager.settings.reminderLeadMinutes)
                        notificationStatus = ok ? "已发送" : "请在系统设置中允许通知"
                    }
                }
                .controlSize(.small)
            }

            if manager.settings.remindersEnabled {
                Picker("提前通知", selection: Bindable(preferences).reminderLeadMinutes) {
                    ForEach([5, 15, 30], id: \.self) { Text("\($0) 分钟").tag($0) }
                }.onChange(of: manager.settings.reminderLeadMinutes) { Task { await manager.syncRemindersAfterPreferenceChange() } }
                Toggle("结束前 10 分钟提醒", isOn: Bindable(preferences).endReminderEnabled)
                    .onChange(of: manager.settings.endReminderEnabled) { Task { await manager.syncRemindersAfterPreferenceChange() } }
                if let message = manager.notificationManager.issueMessage { Text(message).font(.callout).foregroundStyle(.orange) }
            }
            if let notificationStatus {
                Text(notificationStatus).font(.caption).foregroundStyle(.secondary)
            }

            Toggle("开机自动启动", isOn: Binding(
                get: { manager.launchAtLogin.isEnabled },
                set: { manager.launchAtLogin.setEnabled($0) }
            ))
            if let note = manager.launchAtLogin.statusNote {
                Text(note).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - 网络与数据

    private var networkSection: some View {
        Section("网络与数据") {
            HStack {
                Text("网络状态")
                Spacer()
                Text(manager.networkMonitor.campusStatus.displayName)
                    .foregroundStyle(.secondary)
                Button {
                    isProbingNetwork = true
                    Task {
                        await manager.networkMonitor.probeCampusNetwork()
                        isProbingNetwork = false
                    }
                } label: {
                    if isProbingNetwork {
                        ProgressView().controlSize(.mini)
                    } else {
                        Text("重新检测")
                    }
                }
                .controlSize(.small)
                .disabled(isProbingNetwork)
            }

            HStack {
                Text(manager.settings.sportsFunding?.source == .ehallVenueAccount ? "场馆退款余额（上次记录）" : "体育经费（上次记录）")
                Spacer()
                if let funding = manager.settings.sportsFunding {
                    Text("¥\(funding.amount) · \(funding.source.displayName) · \(funding.ageDescription)")
                        .foregroundStyle(.secondary)
                } else {
                    Text("未获取").foregroundStyle(.secondary)
                }
            }

            Button("清除全部本地会话与密码", role: .destructive) {
                showClearConfirm = true
            }
            .disabled(AppRuntime.isIsolated)
            .confirmationDialog("确定清除本机保存的登录状态与密码？", isPresented: $showClearConfirm) {
                Button("清除", role: .destructive) {
                    campusCardInput = ""
                    studentIdInput = ""
                    passwordInput = ""
                    Task {
                        manager.cacheManager.clearAll()
                        await manager.authManager.clearLocalSessions(includeSavedCredentials: true)
                        await manager.refreshAll()
                    }
                }
                Button("取消", role: .cancel) {}
            }
        }
    }

    private var aboutSection: some View {
        Section {
            HStack {
                Text("深大助手")
                Spacer()
                Text("v\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—")（构建 \(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "—")）")
                    .foregroundStyle(.secondary)
                Button("退出应用") { NSApplication.shared.terminate(nil) }
                    .controlSize(.small)
            }
            LabeledContent("校园网内核", value: manager.workspace?.network.displayEngineVersion ?? "未启用")
        }
    }

    private func loadSavedCredentials() {
        guard !didLoadSaved else { return }
        didLoadSaved = true
        desktopVisible = preferences.preferencesDefaults.bool(forKey: DesktopAgenda.preferenceKey)
        if let saved = manager.authManager.readCredentials() {
            campusCardInput = saved.campusCardNumber
            studentIdInput = saved.studentId
            passwordInput = saved.password
        }
        if let payment = manager.authManager.paymentPassword {
            paymentPasswordInput = payment
            paymentPasswordStatus = "已保存"
        }
    }
}
