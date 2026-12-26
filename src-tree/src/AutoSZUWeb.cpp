#include "app_ui.h"
#include "cli.h"
#include "config.h"
#include "file_path.h"
#include "network.h"
#include "network_observation.h"
#include "monitor_policy.h"
#include "monitor_cycle.h"
#include "monitor_schedule.h"
#include "wake_signal.h"
#include "settings.h"
#include "json_store.h"
#include "event_history.h"
#include "app_windows.h"
#include "app_version.h"
#include <regex>
#include "runtime.h"
#include "single_instance.h"
#include "status.h"
#include "verified_auth.h"
#include "dormitory_retry.h"
#include "campus_hint.h"
#include "proxy_auth.h"
#include "config_revision.h"

#include <cstdio>

#ifdef __APPLE__
#include "commands.h"
#include "wifi_outage_policy.h"
#include "wifi_rejoin_followup.h"
#include <future>
#include "wifi_recovery.h"
#include "global_cli.h"
#include "notify.h"
#include "proxy_pause.h"
#include "proxy_tunnel.h"
#endif
#include "sys.h"
#include "uninstall.h"
#include "web.h"

#ifdef __APPLE__
#include "statusbar.h"
#include "runtime_status.h"
#endif

#include <nlohmann/json.hpp>

#include <algorithm>
#include <chrono>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <string>
#include <system_error>
#include <thread>

namespace fs = std::filesystem;

namespace
{
    bool FirstBoot = true;

    // 嵌入宿主 App（如深大预约助手）时由宿主设置 AUTOSZUWEB_EMBEDDED=1：
    // 不创建菜单栏图标、不注册登录自启、不注册全局命令，只保留常驻认证循环。
    bool EmbeddedMode()
    {
        const char* value = std::getenv("AUTOSZUWEB_EMBEDDED");
        return value && std::string(value) == "1";
    }

    [[noreturn]] void ExitWithMessage(const std::string& message)
    {
        AppUI::ShowMessage(message, "提示");
        std::exit(1);
    }

    // 手动认证模式：认证一次后退出，不写配置、不注册自启动、不进入监控循环。
    int RunOneShotAuth(const std::string& account, const std::string& password)
    {
        FirstBoot = false; // 抑制首启认证弹窗，改用控制台输出。
        Auth::Route route;
        Observation::CampusHint hint(GetConfigPath().parent_path());
        const Operation::Cancelled cancelled = [&] { return route.Stale(); };
        const auto context = Observation::DetectCampus(route.env, cancelled);
        if (!cancelled()) hint.Remember(context);
        const auto result = Auth::RunVerifiedAuth(account, password, context, true, route, hint, route.env.tunnelDefault);
        const bool stale = cancelled();
        const bool accepted = !stale && result.CommandSucceeded();
        std::string message = stale ? Auth::FailureName(Auth::Failure::Cancelled) :
            std::string(result.auth.alreadyOnline ? (result.Recovered() ? "校园网已在线，外网复查通过" : "门户显示在线，外网复查未通过") :
                (result.auth.ok ? "认证接口已接受请求" : "认证未完成")) + "；" + result.auth.message;
        if (result.restoreFailed) message += "\n原 Quantumult X 连接未能确认恢复，请打开 Quantumult X 检查。";
        if (!stale && !result.restoreFailed && (result.auth.ok || result.auth.alreadyOnline))
        {
            message += "\n默认路由外网复查：" + result.current.summary;
            if (!result.direct.summary.empty()) message += "\n物理直连外网复查：" + result.direct.summary;
            if (result.dormitoryVerificationPending) message += "\n尚未确认宿舍网连接已恢复。";
        }
        if (PrepareCliConsole())
            std::cout << message << '\n';
        else
            AppUI::ShowMessage(message, "认证结果");
        if (result.auth.failure == Auth::Failure::Busy) return 75;
        return accepted ? 0 : 1;
    }

    // 修改 setting.json 的后台自动认证开关（跳过单实例守卫，可与常驻实例并存）。
    // 运行中的常驻实例在每个监控周期重新读取该字段，约 10 秒内应用。
    int RunSetAutoAuth(bool enabled)
    {
        const fs::path configPath = GetConfigPath();
        if (configPath.empty())
        {
            AppUI::ShowMessage("无法确定配置文件路径。");
            return 1;
        }
        if (!fs::exists(configPath) || !fs::is_regular_file(configPath))
        {
            const std::string message = "尚未完成首次配置，请先启动程序完成配置。";
            if (PrepareCliConsole())
                std::cerr << message << '\n';
            else
                AppUI::ShowMessage(message);
            return 1;
        }

        std::string error;
        if (!Config::WriteAutoAuthEnabled(configPath, enabled, error))
        {
            const std::string message = "修改配置失败：" + error;
            if (PrepareCliConsole())
                std::cerr << message << '\n';
            else
                AppUI::ShowMessage(message);
            return 1;
        }

        // 探测常驻实例是否在运行，用于提示生效时机。
        bool residentRunning = false;
        {
            Runtime::SingleInstanceGuard probe(
                configPath.parent_path() / "AutoSZUWeb.instance.lock");
            residentRunning = !probe.IsPrimary();
        }

        std::string report =
            enabled ? "已开启后台自动认证。" : "已关闭后台自动认证。";
        if (residentRunning)
            report += "\n运行中的实例会通过配置变更通知应用设置；监听不可用时在下一监测周期应用。";
        if (PrepareCliConsole())
            std::cout << report << '\n';
        else
            AppUI::ShowMessage(report);
        return 0;
    }

    // 卸载模式：确认后移除自启动、共享数据与平台痕迹（含程序本体）。
    int RunUninstall()
    {
        if (AppUI::ShowMessage(
                "确定要从本机完全卸载 AutoSZUWeb 吗？\n\n"
                "将删除：开机自启动设置、配置文件与日志、凭据密钥以及程序本体。",
                "卸载确认", true) == AppUI::Button::Cancel)
            return 0;

        std::string error;
        const bool ok = Uninstall::RemoveAll(error);
        const std::string report =
            ok ? std::string("卸载完成。") : "卸载完成，但" + error;
        if (PrepareCliConsole())
            std::cout << report << '\n';
        else
            AppUI::ShowMessage(report, "卸载");
        return ok ? 0 : 1;
    }

#ifdef __APPLE__
    // Only used during the short observation window after reassociation. No login,
    // tunnel change, or wireless operation is part of this check.
    Monitor::Cycle CheckRejoinedCampus(const Observation::Environment& env,
                                      const Operation::Cancelled& cancelled)
    {
        Observation::Campus network; network.env = env;
        auto current = std::async(std::launch::async, [&] {
            return Observation::CheckInternet(nullptr, 3000, false, &network, cancelled);
        });
        auto direct = std::async(std::launch::async, [&] {
            return Observation::CheckInternet(&env, 3000, false, &network, cancelled);
        });
        Monitor::Cycle result;
        result.campus = Observation::DetectCampus(env, cancelled);
        result.current = current.get();
        result.direct = direct.get();
        result.cancelled = cancelled() || result.current.cancelled || result.direct.cancelled;
        return result;
    }

    // Persist the cooldown before any link change so relaunching cannot repeat it.
    bool ReserveWifiRecovery(const fs::path& directory, bool& cooling)
    {
        const auto now = static_cast<long long>(std::time(nullptr));
        std::string error;
        cooling = false;
        return JsonStore::Update(directory / "wifi-recovery-clock.json", true,
            [&](nlohmann::json& data, std::string&) {
                if (!data.is_object()) return false;
                if (data.contains("last_attempt")) {
                    const auto last = data.at("last_attempt").get<long long>();
                    if (last > now || now - last < Monitor::WifiOutage::cooldown) {
                        cooling = true; return false;
                    }
                }
                data["last_attempt"] = now;
                return true;
            }, error);
    }
#endif

    void RunMainLoop()
    {
        const fs::path loginPath = GetConfigPath();
        if (loginPath.empty()) ExitWithMessage("无法确定配置文件路径。");
#ifdef __APPLE__
        if (!EmbeddedMode())
        {
            std::string autoStartError;
            ApplyAutoStart(Config::ReadAutoStartEnabled(loginPath), autoStartError);
        }
#else
        SetAutoStart();
#endif
        FirstBoot = false;
        History::Record("startup", "程序已启动", std::string("版本 ") + AppVersion::String);
        Auth::RetryPolicy ordinaryRetry;
        Monitor::DormitoryRetry dormRetry;
        Monitor::AdaptiveSchedule schedule;
        Monitor::UncertainSchedule uncertainSchedule;
#ifdef __APPLE__
        Monitor::WifiOutage wifiOutage;
        Monitor::WifiRejoinFollowup followup;
        using Phase = Monitor::WifiRejoinFollowup::Phase;
        Phase displayed = Phase::Idle;
        std::string rejoinedInterface;
#endif
        Observation::CampusHint hint(loginPath.parent_path());
        long long nextProxyAttempt = 0;
        Settings::Preferences preferences;
        Observation::Campus context;
        std::string knownNetwork, storedAccount, storedPassword, account, password, ordinaryFailure, savedKey;
        bool refreshCampus = true;
        std::time_t lastFailNotify = 0;
        bool startup = true, configBad = false, sawOnline = false, observedOffline = false, pathProblem = false;
        uint32_t pendingSignals = 0;
        int lastInterval = -1;
        const auto clock = []() -> long long {
            return std::chrono::duration_cast<std::chrono::seconds>(
                std::chrono::steady_clock::now().time_since_epoch()).count();
        };
        const auto wait = [&](int seconds) {
            Status::SetMonitoring(seconds, preferences.powerSaving);
            if (lastInterval != seconds)
            {
                std::fprintf(stdout, "[monitor] next=%ds powerSaving=%d probes=%u\n",
                    seconds, preferences.powerSaving ? 1 : 0, Status::Get().probeCount);
                std::fflush(stdout); lastInterval = seconds;
            }
            pendingSignals = WakeSignal::Wait(std::chrono::seconds(seconds));
        };
        while (true)
        {
            // Immediate retries may skip wait(). Consume each wake exactly once.
            const uint32_t signals = pendingSignals | WakeSignal::Take();
            pendingSignals = 0;
            const Settings::FileRevision configRevision(loginPath);
            Auth::Route route;
            route.settingsChanged = [&] { return !configRevision.Matches(loginPath); };
            const Operation::Cancelled cancelled = [&] { return route.Cancelled(); };
            // A system websheet only schedules a fresh check. It does not invalidate
            // in-flight work, reset cooldowns or authorize a login.
            if (signals & WakeSignal::CaptivePrompt) refreshCampus = true;
            if (signals & (WakeSignal::Network | WakeSignal::Wake))
            {
                schedule.Reset(); uncertainSchedule.Reset(); refreshCampus = true;
#ifdef __APPLE__
                if (signals & WakeSignal::Wake) wifiOutage.OnWake(clock());
                else wifiOutage.ResetSamples();
                Status::SetCampusVerifiedAt(0);
#endif
                hint.ForgetUnsigned();
                if (signals & WakeSignal::Wake) History::Record("wake", "电脑已唤醒", "立即检查连接，未修改代理或网络设置");
                else History::Record("network", "网络环境发生变化", "立即检查连接，未修改代理或网络设置");
            }
            if (Status::ConsumeDiagnosticRequest())
            {
                try { Status::CompleteDiagnostic(Observation::Diagnose()); }
                catch (...) { Status::CompleteDiagnostic("诊断未完成，未修改网络或代理设置。请稍后重试。"); }
            }
            const bool manual = Status::ConsumeManualAuthRequest();
#ifdef __APPLE__
            if (manual || (signals & WakeSignal::Settings)) wifiOutage.EndWakeWindow();
#endif
            nlohmann::json data;
            if (!JsonStore::Read(loginPath, data) || !data.is_object() ||
                !data.contains("Account") || !data["Account"].is_string() ||
                !data.contains("Password") || !data["Password"].is_string())
            {
                const bool exists = fs::exists(loginPath);
                Status::SetState(exists ? Status::State::Attention : Status::State::Paused,
                    exists ? "配置不可读，已停止使用旧凭据；请打开账号设置" : "请从菜单栏打开账号与监测设置，完成首次配置");
                Status::SetRetry("未提交账号密码"); schedule.Reset();
                if (!configBad) History::Record("config", "等待有效账号配置", "未向网络提交凭据");
                configBad = true; wait(60); continue;
            }
            const auto nextAccount = data["Account"].get<std::string>();
            const auto nextPassword = data["Password"].get<std::string>();
            if (manual || nextAccount != storedAccount || nextPassword != storedPassword || configBad)
            {
                auto user = DecryptStr(nextAccount), pass = DecryptStr(nextPassword);
                if (user.empty() || pass.empty())
                {
                    Status::SetState(Status::State::Attention, "无法解密当前配置，已停止使用旧凭据");
                    Status::SetRetry("请检查账号设置；未提交账号密码");
                    if (!configBad) History::Record("config", "账号配置无法解密", "未使用旧凭据重试");
                    configBad = true; wait(60); continue;
                }
                const bool changed = !storedAccount.empty() && (nextAccount != storedAccount || nextPassword != storedPassword);
                account = std::move(user); password = std::move(pass);
                storedAccount = nextAccount; storedPassword = nextPassword; configBad = false;
                savedKey = Auth::SavedCredentialKey(storedAccount, storedPassword);
                if (changed || manual) { ordinaryRetry.Reset(); dormRetry = {}; uncertainSchedule.Reset(); }
                if (changed)
                {
                    Status::CredentialsChanged();
                    ordinaryFailure.clear();
                    refreshCampus = true;
                    History::Record("settings-applied", "新账号配置已应用", "当前正常连接不会被强制重登");
                }
            }
            route.savedCredentialKey = savedKey;
            const auto nextPreferences = Settings::ReadPreferences(loginPath);
            if (preferences.powerSaving != nextPreferences.powerSaving || preferences.stableInterval != nextPreferences.stableInterval)
                schedule.Reset();
            preferences = nextPreferences;
            const bool enabled = preferences.autoAuth;
            Status::SetAutoAuth(enabled);
            if (signals & WakeSignal::Settings)
                History::Record("settings-applied", "监测设置已应用", preferences.powerSaving ? "稳定时逐步降低频率，换网与唤醒立即检查" : "每 10 秒检查，换网与唤醒立即检查");
            const auto& env = route.env;
            if (knownNetwork != env.Key())
            {
#ifdef __APPLE__
                wifiOutage.ResetSamples();
                Status::SetCampusVerifiedAt(0);
#endif
                if (!knownNetwork.empty()) History::Record("network", "网络出口或配置已变化", "旧门户识别结果已作废");
                // Drop the old campus label before potentially slow DNS and portal probes.
                if (!knownNetwork.empty() && enabled)
                {
                    Status::SetState(Status::State::Waiting, "正在识别当前网络");
                    Status::SetNetwork("正在识别…", env.localIp);
                    Status::SetLatency(-1);
                    Status::SetRetry("正在识别当前网络");
                }
                knownNetwork = env.Key();
                ordinaryRetry.NetworkChanged();
                if (!Observation::SamePhysicalNetwork(context.env, env)) dormRetry.policy.NetworkChanged();
                schedule.Reset(); uncertainSchedule.Reset(); refreshCampus = true;
            }
#ifdef __APPLE__
            if (followup.Active() && (!enabled || manual || (signals & WakeSignal::Wake)))
            {
                followup.Stop();
                History::Record("wifi-rejoin-ended", "本轮校园 Wi-Fi 复查已结束", "接下来按当前设置和网络重新检查");
            }
#endif
            if (!enabled && !manual)
            {
#ifdef __APPLE__
                wifiOutage.EndWakeWindow();
#endif
                Status::SetNetwork(context.env.Key() == env.Key() ? Observation::PortalName(context.portal) : "自动认证已关闭", env.localIp);
                Status::SetRetry("自动认证已关闭；仍可诊断或手动认证");
                Status::SetState(Status::State::Paused, "自动认证已关闭"); wait(60); continue;
            }
#ifdef __APPLE__
            // DHCP and association notifications wake the loop; the short fallback
            // polls only local state on the saved campus Wi-Fi, never an external URL.
            if (!manual && !followup.Active() && wifiOutage.InWakeWindow(clock()) &&
                !Monitor::WifiOutage::HasPhysicalRoute(env) &&
                WiFiRecovery::CurrentLink(env.interfaceName) == WiFiRecovery::Detail::Link::Original)
            {
                wifiOutage.ResetSamples();
                Status::SetNetwork("SZU_WLAN", "");
                Status::SetState(Status::State::Waiting, "开盖后正在等待校园网地址和网关");
                Status::SetRetry("取得地址后立即检查校园网"); refreshCampus = true;
                wait(1); continue;
            }
#endif
            const Monitor::Sources probes{
                [&] { return Auth::Probe(cancelled, env); },
                [&] { return Observation::DetectCampus(env, cancelled); },
                [&](const Observation::Campus& campus) {
                    return Observation::CheckInternet(&env, 3000, false, &campus, cancelled);
                }, clock, cancelled
            };
            Monitor::Cycle cycle;
            bool verifyTeachingOutage = false;
#ifdef __APPLE__
            verifyTeachingOutage = wifiOutage.Attempted();
            if (followup.Active())
            {
                const auto classify = [&](const Observation::Environment& nowEnv) {
                    const bool addressed = nowEnv.interfaceName == rejoinedInterface &&
                        !nowEnv.linkLocalOnly && !nowEnv.localIp.empty() && !nowEnv.router.empty();
                    return followup.Observe(clock(), WiFiRecovery::CurrentLink(rejoinedInterface), addressed);
                };
                const auto show = [&](Phase phase) {
                    if (phase == Phase::WaitForAddress || phase == Phase::WaitForLink || phase == Phase::VerifyPaths)
                    {
                        const char* detail = phase == Phase::WaitForAddress ?
                            "已连回校园 Wi-Fi，正在等网络分配地址和网关" : phase == Phase::WaitForLink ?
                            "正在确认是否已连回原校园 Wi-Fi" : "校园 Wi-Fi 已取得地址，正在检查门户和外网";
                        if (displayed != phase) History::Record("wifi-rejoin-progress", detail);
                        Status::SetNetwork(phase == Phase::WaitForLink ? "正在确认 Wi-Fi" : "SZU_WLAN",
                                           phase == Phase::VerifyPaths ? env.localIp : "");
                        Status::SetState(Status::State::Waiting, detail);
                        Status::SetRetry(detail);
                    }
                    else if (phase == Phase::LeftNetwork)
                        History::Record("wifi-rejoin-left", "已离开原校园 Wi-Fi，本轮复查结束", "随后联网结果按当前网络记录");
                    else if (phase == Phase::TimedOut)
                        History::Record("wifi-rejoin-timeout", "校园 Wi-Fi 在 45 秒内未能确认恢复", "继续正常监测，不重复断开 Wi-Fi");
                    displayed = phase;
                };
                const auto phase = classify(env);
                show(phase);
                if (phase != Phase::VerifyPaths)
                {
                    refreshCampus = true;
                    if (followup.Active()) wait(2);
                    continue;
                }
                Status::SetMonitoring(0, preferences.powerSaving, true);
                cycle = CheckRejoinedCampus(env, cancelled);
                const auto after = Observation::ReadEnvironment();
                const auto finalPhase = classify(after);
                if (finalPhase != Phase::VerifyPaths || cycle.cancelled || route.Stale())
                {
                    if (finalPhase != Phase::VerifyPaths) show(finalPhase);
                    refreshCampus = true; continue;
                }
                if (Monitor::VerifiedRejoin(cycle.campus, cycle.current, cycle.direct))
                {
                    followup.Stop();
                    wifiOutage.CampusOnline();
                    History::Record("wifi-verified", "原校园 Wi-Fi 已恢复上网", "重新关联后，教学区会话在线，默认出口与物理直连均通过");
                    cycle.action = Monitor::Action::Healthy;
                    Status::SetLatency(cycle.current.latencyMs);
                }
                else if (cycle.campus.Confirmed() && cycle.campus.session == Observation::Session::Offline)
                {
                    followup.Stop(); refreshCampus = true;
                    History::Record("wifi-rejoin-ended", "校园门户已返回未在线，重新检查认证条件");
                    continue; // Only the ordinary monitor may authorize a login.
                }
                else { refreshCampus = true; wait(2); continue; }
            }
            else
#endif
            {
                auto timing = Monitor::ProbeTiming::Serial;
#ifdef __APPLE__
                if (!manual && wifiOutage.InWakeWindow(clock()) && Monitor::WifiOutage::HasPhysicalRoute(env))
                {
                    if (wifiOutage.Watching(clock()) && Observation::SamePhysicalNetwork(context.env, env))
                        timing = Monitor::ProbeTiming::Recheck;
                    else if (refreshCampus) timing = Monitor::ProbeTiming::WakeRefresh;
                }
#endif
                cycle = Monitor::Observe(enabled, manual, refreshCampus || timing == Monitor::ProbeTiming::Recheck,
                                         context, ordinaryRetry, probes, verifyTeachingOutage, timing);
            }
            if (cycle.cancelled || env.Key() != Observation::ReadEnvironment().Key())
            {
                refreshCampus = true;
                continue;
            }
            if (manual || refreshCampus || cycle.current.state != Observation::Internet::Online)
                hint.Remember(cycle.campus);
            context = cycle.campus;
            refreshCampus = false;
            const auto& current = cycle.current;
            const auto& direct = cycle.direct;
            const bool dorm = context.portal == Observation::Portal::Dormitory;
            auto& observedRetry = dorm ? dormRetry.policy : ordinaryRetry;
            if (dorm)
            {
                dormRetry.Sync(Auth::ReadDormitoryGuard(savedKey), clock());
                cycle.action = Monitor::Decide(enabled, manual, context, current, direct, observedRetry, clock());
            }
            const auto retryText = [&](bool dormitory) -> std::string {
                const auto& retry = dormitory ? dormRetry.policy : ordinaryRetry;
                if (retry.blocked && retry.failure == Auth::Failure::UnknownAcType)
                    return "当前网络已暂停自动尝试，请从菜单打开手动认证网页";
                if (retry.blocked && dormitory)
                {
                    if (retry.failure == Auth::Failure::Credentials)
                        return "宿舍自动登录已暂停，请核对校园卡号和统一身份认证密码。";
                    if (retry.failure == Auth::Failure::AccountRestricted)
                        return "宿舍自动登录已暂停，请检查账号状态和在线设备数。";
                    return "宿舍自动登录已暂停，请检查学校认证页。";
                }
                return retry.blocked ? std::string("已暂停自动尝试；处理账号后点“立即认证”重试")
                    : std::to_string(retry.Remaining(clock())) + " 秒后重试（" + Auth::FailureName(retry.failure) + "）";
            };
            const bool currentOnline = current.state == Observation::Internet::Online;
            Status::SetNetwork(Observation::PortalName(context.portal), env.localIp);
            if (startup)
            {
                std::fprintf(stdout, "[diag] v=%s external_online=%d campus=%s latency=%dms\n",
                    AppVersion::String, currentOnline ? 1 : 0, Observation::PortalName(context.portal), Status::Get().latencyMs);
                std::fflush(stdout); startup = false;
                History::Record("connectivity", currentOnline ? "启动检查：外网可用" : "启动检查：外网未通过",
                    "探测结果不等同于账号认证结果");
            }
            const auto action = cycle.action;
#ifdef __APPLE__
            if (wifiOutage.Attempted() && action == Monitor::Action::Healthy &&
                context.portal == Observation::Portal::Teaching)
            {
                if (route.Stale()) { refreshCampus = true; continue; }
                if (Monitor::VerifiedRejoin(context, current, direct))
                {
                    History::Record("wifi-online", "当前教学区外网复查通过", "这是当前连接的结果，本轮自动重连的复查已结束");
                    wifiOutage.CampusOnline();
                }
                else
                {
                    Status::SetState(Status::State::Attention, "外网已可用，教学区门户尚未确认会话在线");
                    Status::SetRetry("稍后复查校园会话，无需重复提交密码");
                    refreshCampus = true; wait(10); continue;
                }
            }
            const auto sampledAt = clock();
            const bool rejoinDue = !manual && wifiOutage.Observe(cycle, sampledAt);
            const bool quick = rejoinDue && wifiOutage.InWakeWindow(sampledAt);
#endif
            const bool connected = manual ? currentOnline : action == Monitor::Action::Healthy;
            if (!connected)
            {
                schedule.Reset();
                if (sawOnline && !observedOffline)
                    History::Record("offline", "检测到连接中断", currentOnline
                        ? "校园 Wi-Fi 的会话或物理直连尚未通过复查" : "默认出口外网检查未通过");
                observedOffline = true;
            }
            else
            {
                if (observedOffline) History::Record("recovered", "外网检查已恢复",
                    std::string("默认路径 HTTP 204 验证通过；当前网络：") + Observation::PortalName(context.portal));
                sawOnline = true; observedOffline = false; pathProblem = false;
            }
            const bool allowPause = env.tunnelDefault && (manual || clock() >= nextProxyAttempt);
            bool investigate = false;
#ifdef __APPLE__
            investigate = allowPause && (manual || observedRetry.CanAttempt(clock())) &&
                ProxyAuth::Investigate(action, manual, hint.Matches(env), context.session, current.state) &&
                ProxyTunnel::Connected().has_value();
#endif
            if (action == Monitor::Action::Healthy)
            {
#ifdef __APPLE__
                if (NativeEvents::ReportOnlineSession(context, current, direct, [&] { return route.Stale(); }))
                    History::Record("captive-online", "已向 macOS 确认校园网已有在线会话", "物理直连 HTTP 204 复查通过");
                if (route.Stale()) { refreshCampus = true; continue; }
#endif
                uncertainSchedule.Reset();
                if (!observedRetry.blocked) observedRetry.Reset();
                const bool needsAttention = observedRetry.blocked && observedRetry.failure != Auth::Failure::UnknownAcType;
                Status::SetRetry(needsAttention ? retryText(dorm) : "外网已可用，无需重复认证", needsAttention);
                Status::SetState(Status::State::Online, needsAttention ?
                    (dorm ? "目前可上网。上次宿舍认证失败，保存的凭据尚未验证通过" : ordinaryFailure) :
                    (context.Confirmed() ? "" : "当前网络可用；校园网自动认证待命"));
#ifdef __APPLE__
                if (verifyTeachingOutage && Monitor::VerifiedRejoin(context, current, direct))
                    Status::SetCampusVerifiedAt(static_cast<long long>(std::time(nullptr)));
#endif
                wait(schedule.Healthy(preferences.powerSaving, preferences.stableInterval)); continue;
            }
            if (action == Monitor::Action::Waiting && !investigate)
            {
                Status::SetRetry(env.linkLocalOnly ? "等待 Wi-Fi 完成 DHCP 地址分配" : "待命：未提交账号密码");
                Status::SetState(Status::State::Waiting, context.evidence, !env.localIp.empty() && !env.linkLocalOnly);
                wait(env.localIp.empty() ? 5 : 30);
                continue;
            }
            if (action == Monitor::Action::PathProblem)
            {
                uncertainSchedule.Reset();
                Status::SetRetry("物理直连可用，已避免重复认证");
                Status::SetState(Status::State::Attention, "物理直连可用，默认路由探测异常；可运行诊断检查出口");
                if (!pathProblem) History::Record("path", "默认路由异常，物理直连可用", "可运行诊断检查出口路径");
                pathProblem = true; wait(30); continue;
            }
            if (action == Monitor::Action::NeedUser || action == Monitor::Action::Cooling)
            {
                Status::SetRetry(retryText(dorm), observedRetry.blocked);
                Status::SetState(observedRetry.blocked ? Status::State::Attention : Status::State::Offline,
                                 dorm ? dormRetry.detail : ordinaryFailure);
                wait(static_cast<int>(observedRetry.blocked ? 30 : std::max(1LL, std::min(30LL, observedRetry.Remaining(clock()))))); continue;
            }
#ifdef __APPLE__
            if (rejoinDue)
            {
                // A CLI login can be changing routes while the resident observes.
                // Acquire its lock and repeat every probe before touching Wi-Fi.
                Runtime::SingleInstanceGuard lock(loginPath.parent_path() / "authentication.lock");
                if (lock.IsPrimary() && !route.Stale())
                {
                    const auto fresh = Monitor::Observe(true, false, true, context, observedRetry, probes, false,
                        quick ? Monitor::ProbeTiming::Recheck : Monitor::ProbeTiming::Serial);
                    if (route.Stale() || !wifiOutage.Confirm(fresh, context.env, quick, clock()))
                    {
                        wifiOutage.EndWakeWindow(); refreshCampus = true; continue;
                    }
                    if (!WiFiRecovery::Ready(fresh.campus))
                    {
                        wifiOutage.Defer(clock());
                        History::Record("wifi-rejoin-skipped", "未能确认原校园 Wi-Fi，已保留当前连接",
                            "仅对已识别的教学区无线网络尝试重新关联");
                    }
                    else if (!route.Stale() && (!quick || wifiOutage.InWakeWindow(clock())))
                    {
                        bool cooling = false;
                        if (!ReserveWifiRecovery(loginPath.parent_path(), cooling))
                        {
                            wifiOutage.Defer(clock());
                            if (!cooling)
                                History::Record("wifi-rejoin-skipped", "未能安全记录重连时间，已保留当前连接");
                        }
                        else
                        {
                            wifiOutage.Tried(clock());
                            Status::SetState(Status::State::Waiting, "正在连回原校园 Wi-Fi");
                            Status::SetRetry("正在连回原校园 Wi-Fi，随后会自动检查外网");
                            History::Record("wifi-rejoin-start", "教学区外网持续不通，尝试重新关联原 Wi-Fi",
                                quick ? "开盖后连续检查未通过，已在锁内再查门户和两条外网路径，未提交密码" :
                                        "已在认证锁内重新验证门户、默认出口与物理直连，未提交密码");
                            const auto result = WiFiRecovery::Reassociate(fresh.campus, [&] { return route.Stale(); });
                            const char* detail = result == WiFiRecovery::Result::Requested
                                ? "系统已受理，等待重新检查门户与外网"
                                : result == WiFiRecovery::Result::Changed ? "网络或设置已变，结束本次操作"
                                : result == WiFiRecovery::Result::Unavailable ? "无法确认原校园 Wi-Fi，未请求重新关联"
                                : "系统未确认重新关联，继续监测外网";
                            History::Record("wifi-rejoin-result", "校园 Wi-Fi 重新关联检查结束", detail);
                            Status::SetRetry(detail);
                            refreshCampus = true; uncertainSchedule.Reset();
                            if (result == WiFiRecovery::Result::Requested)
                            {
                                rejoinedInterface = fresh.campus.env.interfaceName;
                                displayed = Phase::Idle;
                                followup.Start(clock());
                                continue; // Release the lock and inspect the fresh Wi-Fi/DHCP state immediately.
                            }
                            wait(2); continue;
                        }
                    }
                }
            }
#endif
            if (action == Monitor::Action::Uncertain && !investigate)
            {
                int delay = uncertainSchedule.Next();
#ifdef __APPLE__
                if (wifiOutage.Watching(clock()))
                    delay = std::min(delay, wifiOutage.InWakeWindow(clock()) ? 1 : 8);
#endif
                const auto reason = direct.dnsFailures > 0 ? "物理网络 DNS 或外网探测未通过" :
                    (context.session == Observation::Session::Online ? "门户显示在线，外网探测未通过" : "外网检测失败，认证状态仍不明确");
                Status::SetState(Status::State::Attention, reason, context.session == Observation::Session::Online);
                Status::SetRetry(std::to_string(delay) + " 秒后复查；可运行诊断或手动恢复");
                if (delay == 2) History::Record("uncertain", "等待确认故障原因", reason);
                wait(delay); continue;
            }
            const auto verified = Auth::RunVerifiedAuth(account, password, context, manual, route, hint, allowPause, investigate);
            const auto& result = verified.auth;
            // An unidentified portal can become a dorm login on the physical
            // path. Its result must never block the next teaching login.
            const bool usedDorm = verified.portal == Observation::Portal::Dormitory;
            auto& retry = usedDorm ? dormRetry.policy : ordinaryRetry;
            auto& lastFailure = usedDorm ? dormRetry.detail : ordinaryFailure;
            if (verified.pauseAttempted)
            {
                nextProxyAttempt = clock() + 300;
                refreshCampus = true;
                // A restored tunnel may receive a new utun number on the same physical network.
                // Keep the retry policy and invalidate the cached portal for the next cycle.
                knownNetwork = route.env.Key();
            }
            if (verified.restoreFailed)
            {
                if (!route.Interrupted() && result.failure != Auth::Failure::None &&
                    result.failure != Auth::Failure::Cancelled)
                {
                    retry.Fail(result.failure, clock());
                    lastFailure = std::string(Auth::FailureName(result.failure)) + "；" + result.message;
                }
                Status::SetState(Status::State::Attention, "原 Quantumult X 连接未能确认恢复，请打开 Quantumult X 检查");
                Status::SetRetry(result.ok ? "校园网接口已接受认证" : "请查看最近故障与恢复");
                wait(30); continue;
            }
            if (route.Stale() || result.failure == Auth::Failure::Cancelled)
            {
                refreshCampus = true;
                Status::SetState(Status::State::Waiting, "网络或配置已变化，正在重新检查");
                Status::SetRetry("上一操作已结束");
                continue;
            }
            if (verified.dormitoryDeferred)
            {
                // A CLI attempt finished between observation and acquiring the lock.
                refreshCampus = true;
                Status::SetState(Status::State::Waiting, "已取得最近一次宿舍认证结果，正在复查连接");
                Status::SetRetry("本轮未重复提交账号密码");
                wait(1); continue;
            }
            if (result.failure == Auth::Failure::Busy)
            {
                Status::SetState(Status::State::Waiting, result.message);
                Status::SetRetry("等待正在进行的认证完成");
                wait(2); continue;
            }
#ifdef __APPLE__
            if (NativeEvents::ReportPortalRecovery(context, verified, [&] { return route.Stale(); }))
                History::Record("captive-online", "已向 macOS 报告校园网恢复", "物理直连 HTTP 204 复查通过");
#endif
            if (result.alreadyOnline)
            {
                if (verified.Recovered())
                {
                    uncertainSchedule.Reset(); retry.Reset(); sawOnline = true; observedOffline = false; pathProblem = false;
                    Status::SetState(Status::State::Online, "校园网已在线，外网复查通过");
                    Status::SetRetry("连接已恢复");
                    History::Record("recovered", "已有会话的外网检查通过", "默认路由 HTTP 204 验证通过");
                    wait(schedule.Healthy(preferences.powerSaving, preferences.stableInterval));
                }
                else
                {
                    const bool directOnline = verified.direct.state == Observation::Internet::Online;
                    Status::SetState(Status::State::Attention, directOnline ?
                        "物理直连可上网，默认出口的外网复查失败" : "已检测到在线状态，外网复查仍未通过");
                    Status::SetRetry(directOnline ? "请检查代理路径" : "可运行诊断检查 DNS 和出口路径");
                    wait(uncertainSchedule.Next());
                }
                continue;
            }
            if (verified.sessionUncertain)
            {
                refreshCampus = true;
                Status::SetState(Status::State::Attention, usedDorm && !result.message.empty() ?
                    result.message : "门户或会话状态待确认，正在等待复查");
                Status::SetRetry("30 秒后重新识别门户");
                wait(30); continue;
            }
            if (result.failure == Auth::Failure::NotCampus)
            {
                refreshCampus = true; Status::SetRetry("待命：未提交账号密码");
                Status::SetState(Status::State::Waiting, result.message);
                History::Record("auth-blocked", "校园门户未能再次确认", "已阻止提交账号密码"); wait(30); continue;
            }
            if (result.ok)
            {
                History::Record("auth-accepted", "认证接口已接受请求", "仍需验证外网，暂不记为已恢复");
                if (verified.Recovered())
                {
                    uncertainSchedule.Reset();
                    retry.Reset(); sawOnline = true; observedOffline = false; pathProblem = false;
                    Status::SetRetry("认证接口已接受；外网复查通过"); Status::SetState(Status::State::Online);
                    History::Record("recovered", "认证后外网检查通过", "连接已恢复");
#ifdef __APPLE__
                    Notify::Post("校园网连接已恢复", "认证接口已接受，外网检查通过", false);
#endif
                    wait(schedule.Healthy(preferences.powerSaving, preferences.stableInterval)); continue;
                }
                if (verified.direct.state == Observation::Internet::Online)
                {
                    retry.Reset(); Status::SetRetry("已停止重复认证，请检查代理路径");
                    Status::SetState(Status::State::Attention, "认证后直连可用，当前路径异常");
                    History::Record("path", "认证后直连可用，当前路径异常", "已停止重复认证"); wait(30); continue;
                }
                retry.Fail(Auth::Failure::Transport, clock()); retry.nextAttempt = std::max(retry.nextAttempt, clock() + 60);
                lastFailure = "认证接口已接受，连接恢复仍待确认；60 秒后再试";
                WriteAuthLog("复查", false, "", lastFailure);
                History::Record("verify-failed", "认证后外网复查未通过", "至少等待 60 秒，不将接口接受记为恢复");
            }
            else
            {
                retry.Fail(result.failure, clock());
                if (result.failure == Auth::Failure::UnknownAcType) refreshCampus = true;
#ifdef __APPLE__
                // If the only obstacle to a first direct check was the five-minute pause limit,
                // schedule that check before treating the controller error as persistent.
                if (result.failure == Auth::Failure::UnknownAcType && env.tunnelDefault &&
                    !allowPause && ProxyTunnel::Connected())
                {
                    retry.blocked = false;
                    retry.nextAttempt = nextProxyAttempt;
                }
#endif
                lastFailure = std::string(Auth::FailureName(result.failure)) + "；" + result.message;
                std::smatch match;
                const std::regex pattern("[Ee][0-9]{4}");
                const std::string code = std::regex_search(result.message, match, pattern) ? "；错误码 " + match.str() : "";
                History::Record("auth-failed", "认证未完成", std::string(Auth::FailureName(result.failure)) + code + "；" + retryText(usedDorm));
            }
            Status::SetRetry(retryText(usedDorm), retry.blocked);
            Status::SetState(retry.blocked ? Status::State::Attention : Status::State::Offline, lastFailure);
            WriteAuthLog("重试策略", false, "", std::string(Auth::FailureName(retry.failure)) + "；" + retryText(usedDorm));
#ifdef __APPLE__
            const auto now = std::time(nullptr);
            if (now - lastFailNotify >= 300)
            {
                lastFailNotify = now;
                Notify::Post(retry.blocked ? "校园网认证需要处理" : "校园网认证暂未完成",
                    retry.blocked ? retryText(usedDorm) : "正在等待重试，可运行一键诊断", retry.blocked);
            }
#endif
            wait(1);
        }
    }

    void StartResident()
    {
#ifdef __APPLE__
        if (EmbeddedMode())
        {
            // 嵌入模式：宿主 App 负责菜单栏与登录自启，这里只跑认证循环。
            // 状态以 runtime-status.json 形式对外发布，宿主轮询读取。
            RuntimeStatus::StartPublisher();
            const bool watching = NativeEvents::Start();
            std::fprintf(stdout, "[events] native=%d\n", watching ? 1 : 0); std::fflush(stdout);
            std::thread([] { RunMainLoop(); }).detach();
            StatusBar::RunEmbedded();
            return;
        }

        GlobalCli::EnsureOnStartup();
        // 主线程跑菜单栏事件循环，认证循环放后台线程。
        Notify::Setup();
        if (StatusBar::Install())
        {
            const bool watching = NativeEvents::Start();
            std::fprintf(stdout, "[events] native=%d\n", watching ? 1 : 0); std::fflush(stdout);
            std::thread([] { RunMainLoop(); }).detach();
            if (!fs::is_regular_file(GetConfigPath())) AppWindows::ShowSettings();
            StatusBar::Run();
            return;
        }
#endif
        RunMainLoop();
    }


}

// 供 web.cpp 控制首次认证弹窗。
bool IsFirstBoot()
{
    return FirstBoot;
}

int main(int argc, char* argv[])
{
#ifdef __APPLE__
    if (argc == 2 && std::string(argv[1]) == ProxyPause::HelperArgument) return ProxyPause::RunHelper();
#endif
    const Cli::Parsed parsed = Cli::Parse(GetUtf8Arguments(argc, argv));

    if (parsed.action == Cli::Action::Help)
    {
        if (PrepareCliConsole())
            Cli::PrintUsage(std::cout, parsed.helpTopic);
        return 0;
    }
    if (parsed.action == Cli::Action::Version)
    {
        if (PrepareCliConsole())
            std::cout << AppVersion::String << '\n';
        else
            AppUI::ShowMessage(AppVersion::String, "AutoSZUWeb 版本");
        return 0;
    }
    if (parsed.action == Cli::Action::UsageError)
    {
        if (PrepareCliConsole())
        {
#ifdef __APPLE__
            return Commands::ReportUsageError(parsed.json);
#else
            std::cerr << "参数无效。\n\n";
            Cli::PrintUsage(std::cerr);
#endif
        }
        return 2;
    }
#ifdef __APPLE__
    if (parsed.action == Cli::Action::Command)
        return Commands::Run(parsed);
#endif
    if (parsed.action == Cli::Action::Uninstall)
        return RunUninstall();
    if (parsed.action == Cli::Action::Diagnose)
    {
        std::cout << Observation::Diagnose();
        return 0;
    }
    if (parsed.action == Cli::Action::DiagnoseWindow)
    {
#ifdef __APPLE__
        StatusBar::ShowDiagnosticWindow();
#else
        std::cout << Observation::Diagnose();
#endif
        return 0;
    }
    Runtime::LifecycleGuard lifecycle(GetUsersFolderPath(), Runtime::LifecycleAccess::Shared);
    if (!lifecycle.IsLocked())
    {
        if (PrepareCliConsole()) std::cerr << lifecycle.Error() << '\n';
        else AppUI::ShowMessage(lifecycle.Error());
        return 3;
    }
    if (parsed.action == Cli::Action::SettingsWindow || parsed.action == Cli::Action::HistoryWindow)
    {
#ifdef __APPLE__
        if (parsed.action == Cli::Action::SettingsWindow) AppWindows::ShowSettings(true);
        else AppWindows::ShowHistory(true);
#endif
        return 0;
    }
    if (parsed.action == Cli::Action::OneShotAuth || parsed.action == Cli::Action::InteractiveAuth ||
        parsed.action == Cli::Action::PasswordStdinAuth)
    {
        std::string account, password, error;
        if (!Cli::ReadLoginCredentials(parsed, account, password, error))
        {
            std::cerr << error << '\n';
            return 2;
        }
        if (!JsonStore::SecureDataDirectory(GetConfigPath(), error))
        {
            std::cerr << error << '\n';
            return 1;
        }
        return RunOneShotAuth(account, password);
    }
    if (parsed.action == Cli::Action::SetAutoAuth)
        return RunSetAutoAuth(parsed.autoAuthEnabled);

    const fs::path configPath = GetConfigPath();
    if (configPath.empty())
        ExitWithMessage("无法确定配置文件路径。");
    std::string permissionError;
    if (!JsonStore::SecureDataDirectory(configPath, permissionError))
        ExitWithMessage(permissionError);
    Runtime::SingleInstanceGuard instanceGuard(
        configPath.parent_path() / "AutoSZUWeb.instance.lock");
    if (!instanceGuard.IsPrimary())
        return 0;

    StartResident();
    return 0;
}
