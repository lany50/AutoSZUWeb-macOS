#include "commands.h"
#include "wifi_recovery.h"

#include "app_version.h"
#include "auth_attempt.h"
#include "campus_hint.h"
#include "config.h"
#include "config_revision.h"
#include "event_history.h"
#include "file_path.h"
#include "global_cli.h"
#include "json_store.h"
#include "network_observation.h"
#include "resident.h"
#include "settings.h"
#include "single_instance.h"
#include "sys.h"
#include "uninstall.h"
#include "verified_auth.h"

#include <nlohmann/json.hpp>

#include <ctime>
#include <cstdlib>
#include <deque>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <optional>
#include <stdexcept>
#include <string>
#include <unistd.h>
#include <vector>

namespace fs = std::filesystem;
using Json = nlohmann::json;

namespace Commands
{
    namespace
    {
        struct CommandError : std::runtime_error
        {
            std::string code;
            int exitCode;
            CommandError(std::string id, const std::string& message, int status = 1)
                : std::runtime_error(message), code(std::move(id)), exitCode(status) {}
        };

        std::string LocalDate()
        {
            const auto now = std::time(nullptr);
            std::tm local{};
            localtime_r(&now, &local);
            char buffer[16] = {};
            std::strftime(buffer, sizeof(buffer), "%Y-%m-%d", &local);
            return buffer;
        }

        std::string FormatTimestamp(long long epoch)
        {
            const auto ts = static_cast<std::time_t>(epoch);
            std::tm local{};
            localtime_r(&ts, &local);
            char buffer[32] = {};
            std::strftime(buffer, sizeof(buffer), "%Y-%m-%d %H:%M:%S", &local);
            return buffer;
        }

        fs::path RequireConfigPath()
        {
            const fs::path path = GetConfigPath();
            if (path.empty()) throw CommandError("path_unavailable", "无法确定配置文件路径");
            std::error_code ec;
            if (!fs::is_regular_file(path, ec) || ec)
                throw CommandError("config_missing", "尚未完成首次配置，请先配置账号");
            return path;
        }

        void EnsureSecureDataDir()
        {
            const fs::path configPath = GetConfigPath();
            if (configPath.empty()) throw CommandError("path_unavailable", "无法确定配置文件路径");
            std::string error;
            if (!JsonStore::SecureDataDirectory(configPath, error))
                throw CommandError("data_security", error);
        }

        Json BuildConfigSummary()
        {
            const fs::path configPath = GetConfigPath();
            if (configPath.empty()) throw CommandError("path_unavailable", "无法确定配置文件路径");
            std::error_code ec;
            const bool exists = fs::is_regular_file(configPath, ec) && !ec;
            const auto summary = Settings::ReadSummary(configPath);
            const bool autoStartEnabled = Config::ReadAutoStartEnabled(configPath);
            return {
                {"config_path", configPath.u8string()},
                {"config_exists", exists},
                {"config_valid", summary.valid},
                {"credentials_saved", summary.hasCredentials},
                {"account_hint", summary.accountHint},
                {"auto_auth", summary.preferences.autoAuth},
                {"power_saving", summary.preferences.powerSaving},
                {"stable_interval", summary.preferences.stableInterval},
                {"autostart_enabled", autoStartEnabled},
                {"autostart_registered", IsAutoStartRegistered()}
            };
        }

        bool LoadSavedCredentials(const fs::path& configPath, std::string& account,
                                  std::string& password, std::string& key, std::string& error)
        {
            nlohmann::json data;
            if (!JsonStore::Read(configPath, data) || !data.is_object())
            {
                error = "配置文件无法读取或格式异常";
                return false;
            }
            if (!data.contains("Account") || !data["Account"].is_string() ||
                !data.contains("Password") || !data["Password"].is_string())
            {
                error = "配置中尚未保存账号或密码";
                return false;
            }
            const auto& encryptedAccount = data["Account"].get_ref<const std::string&>();
            const auto& encryptedPassword = data["Password"].get_ref<const std::string&>();
            account = DecryptStr(encryptedAccount);
            password = DecryptStr(encryptedPassword);
            if (account.empty() || password.empty())
            {
                const std::string detail = GetCredentialError();
                error = detail.empty() ? "无法解密已保存的校园网凭据" : detail;
                return false;
            }
            key = Auth::SavedCredentialKey(encryptedAccount, encryptedPassword);
            return true;
        }

        Json RunAuthCommand(const Cli::Parsed& parsed)
        {
            EnsureSecureDataDir();
            std::string account = parsed.account;
            std::string password;
            std::string savedKey;
            std::string error;
            Auth::Route route;
            if (parsed.saved)
            {
                const fs::path configPath = RequireConfigPath();
                route.settingsChanged = [configPath, before = Settings::FileRevision(configPath)] {
                    return !before.Matches(configPath);
                };
                if (!LoadSavedCredentials(configPath, account, password, savedKey, error))
                    throw CommandError("credentials_unavailable", error);
            }
            else
            {
                if (!Cli::ReadSecretPassword(parsed.passwordStdin, parsed.json, password, error))
                    throw CommandError("password_input", error, 2);
            }

            route.savedCredentialKey = savedKey;
            Observation::CampusHint hint(GetConfigPath().parent_path());
            const Operation::Cancelled cancelled = [&] { return route.Stale(); };
            const auto context = Observation::DetectCampus(route.env, cancelled);
            if (!cancelled()) hint.Remember(context);
            const auto result = Auth::RunVerifiedAuth(
                account, password, context, true, route, hint, route.env.tunnelDefault);
            const bool stale = cancelled();
            const bool accepted = !stale && result.CommandSucceeded();

            Json payload = {
                {"authenticated", accepted},
                {"internet_verified", result.Recovered() && accepted},
                {"already_online", result.auth.alreadyOnline},
                {"method", result.auth.method},
                {"portal", Observation::PortalName(context.portal)},
                {"message", stale ? std::string(Auth::FailureName(Auth::Failure::Cancelled)) : result.auth.message},
                {"restore_failed", result.restoreFailed},
                {"dormitory_verification_pending", result.dormitoryVerificationPending},
                {"default_route", result.current.summary},
                {"physical_direct", result.direct.summary}
            };

            if (result.auth.failure == Auth::Failure::Busy)
                throw CommandError("busy", result.auth.message, 75);
            // The installed menu-bar host treats exit 0 as verified recovery.
            // Standalone CLI retains its documented "login acknowledged" exit code.
            const auto* embedded = std::getenv("AUTOSZUWEB_EMBEDDED");
            if (!stale && !result.restoreFailed && result.auth.failure == Auth::Failure::None &&
                (result.auth.alreadyOnline || (result.auth.ok && embedded && std::string(embedded) == "1")) &&
                !result.Recovered())
                throw CommandError("connectivity_unverified",
                    result.direct.state == Observation::Internet::Online
                        ? "物理直连可用，默认出口的外网复查未通过，请检查代理连接"
                        : (result.auth.alreadyOnline ? "门户报告已有会话，外网复查未通过，尚未确认连接恢复"
                                                     : "门户已接受认证，外网复查未通过，尚未确认连接恢复"), 1);
            if (!accepted)
            {
                std::string msg = stale ? std::string(Auth::FailureName(Auth::Failure::Cancelled)) : result.auth.message;
                if (result.restoreFailed)
                    msg += "；原 Quantumult X 连接未能确认恢复，请打开 Quantumult X 检查";
                throw CommandError("auth_failed", msg, 1);
            }
            return payload;
        }

        Json ReadAuthLog(const Cli::Parsed& parsed)
        {
            const fs::path root = GetConfigPath().parent_path();
            if (root.empty()) throw CommandError("path_unavailable", "无法确定日志路径");
            const std::string date = parsed.date.empty() ? LocalDate() : parsed.date;
            const fs::path path = root / "logs" / ("auth_" + date + ".log");
            std::error_code ec;
            const auto st = fs::symlink_status(path, ec);
            if (ec || st.type() == fs::file_type::not_found)
                return {{"log_path", path.u8string()}, {"date", date}, {"lines", Json::array()}};
            if (st.type() != fs::file_type::regular)
                throw CommandError("log_read", "日志路径不是普通文件");
            std::ifstream input(path, std::ios::binary);
            if (!input) throw CommandError("log_read", "无法读取认证日志");
            std::deque<std::string> lines;
            std::string line;
            while (std::getline(input, line))
            {
                if (!line.empty() && line.back() == '\r') line.pop_back();
                for (auto& ch : line)
                    if (static_cast<unsigned char>(ch) < 0x20) ch = ' ';
                if (line.size() > 600) line.resize(600);
                lines.push_back(std::move(line));
                if (lines.size() > parsed.tail) lines.pop_front();
            }
            if (input.bad()) throw CommandError("log_read", "读取认证日志时发生错误");
            return {{"log_path", path.u8string()}, {"date", date}, {"lines", lines}};
        }

        Json ReadEventLog(const Cli::Parsed& parsed)
        {
            const fs::path path = History::DefaultPath();
            const auto events = History::Read(path);
            Json items = Json::array();
            const size_t limit = std::min(parsed.tail, events.size());
            for (size_t i = 0; i < limit; ++i)
            {
                items.push_back({
                    {"time", events[i].timestamp},
                    {"formatted_time", FormatTimestamp(events[i].timestamp)},
                    {"kind", events[i].kind},
                    {"title", events[i].title},
                    {"detail", events[i].detail}
                });
            }
            return {{"events_path", path.u8string()}, {"count", items.size()}, {"events", items}};
        }

        int EmitJsonError(const std::string& code, const std::string& message, int status)
        {
            std::cout << Json{{"ok", false}, {"error", {{"code", code}, {"message", message}}}}
                .dump(-1, ' ', false, Json::error_handler_t::replace) << '\n';
            return status;
        }

        void PrintHuman(const std::string& command, const Json& data)
        {
            if (command == "version")
            {
                std::cout << data.value("version", "") << '\n';
                return;
            }
            if (command == "status")
            {
                std::cout << "AutoSZUWeb " << data.value("version", "") << "\n";
                const bool running = data.value("running", false);
                const long long pid = data.value("pid", 0LL);
                std::cout << "常驻进程：" << (running ? ("运行中（PID " + std::to_string(pid) + "）") : "未运行") << "\n";
                if (!data.value("running_hint", "").empty())
                    std::cout << "进程提示：" << data.value("running_hint", "") << "\n";
                std::cout << "配置文件：" << (data.value("config_exists", false) ? data.value("config_path", "") : "尚未配置") << "\n";
                std::cout << "账号状态：" << data.value("account_hint", "尚未配置") << "\n";
                std::cout << "自动认证：" << (data.value("auto_auth", true) ? "开启" : "关闭") << "\n";
                std::cout << "省电模式：" << (data.value("power_saving", true) ? "开启" : "关闭")
                          << "（稳定间隔 " << data.value("stable_interval", 60) << " 秒）\n";
                std::cout << "登录自启：" << (data.value("autostart_enabled", true) ? "开启" : "关闭")
                          << "（系统登记：" << (data.value("autostart_registered", false) ? "已登记" : "未登记") << "）\n";
                if (data.contains("global_cli") && data["global_cli"].is_object())
                {
                    const auto& cli = data["global_cli"];
                    std::cout << "全局命令：" << (cli.value("enabled", true) ? "启用" : "禁用")
                              << "（软链：" << (cli.value("registered", false) ? "已就绪" : "未就绪")
                              << "，PATH：" << (cli.value("visible", false) ? "可见" : "待刷新或未加入") << "）\n";
                    if (!cli.value("hint", "").empty())
                        std::cout << "命令提示：" << cli.value("hint", "") << "\n";
                }
                return;
            }
            if (command == "config show")
            {
                std::cout << "配置文件：" << (data.value("config_exists", false) ? data.value("config_path", "") : "尚未配置") << "\n";
                std::cout << "账号状态：" << data.value("account_hint", "尚未配置") << "\n";
                std::cout << "自动认证：" << (data.value("auto_auth", true) ? "开启" : "关闭") << "\n";
                std::cout << "省电模式：" << (data.value("power_saving", true) ? "开启" : "关闭")
                          << "（稳定间隔 " << data.value("stable_interval", 60) << " 秒）\n";
                std::cout << "登录自启：" << (data.value("autostart_enabled", true) ? "开启" : "关闭")
                          << "（系统登记：" << (data.value("autostart_registered", false) ? "已登记" : "未登记") << "）\n";
                return;
            }
            if (command == "config set-credentials")
            {
                std::cout << "凭据已加密保存。";
                if (data.value("resident_running", false))
                    std::cout << "运行中的常驻进程会自动加载新凭据。";
                std::cout << "\n";
                return;
            }
            if (command == "config auto-auth")
            {
                std::cout << (data.value("auto_auth", true) ? "已开启后台自动认证。" : "已关闭后台自动认证。") << "\n";
                return;
            }
            if (command == "auth")
            {
                std::cout << (data.value("already_online", false) ? "已有会话，外网复查通过" : "认证接口已接受请求")
                          << "；" << data.value("message", "") << "\n";
                if (!data.value("default_route", "").empty())
                    std::cout << "默认路由外网复查：" << data.value("default_route", "") << "\n";
                if (!data.value("physical_direct", "").empty())
                    std::cout << "物理直连外网复查：" << data.value("physical_direct", "") << "\n";
                if (!data.value("internet_verified", false))
                    std::cout << "尚未确认连接已恢复。\n";
                return;
            }
            if (command.rfind("autostart ", 0) == 0)
            {
                std::cout << "登录自启偏好：" << (data.value("enabled", true) ? "开启" : "关闭")
                          << "；LaunchAgent：" << (data.value("registered", false) ? "已登记" : "未登记") << "\n";
                return;
            }
            if (command.rfind("resident ", 0) == 0)
            {
                const bool running = data.value("running", false);
                const long long pid = data.value("pid", 0LL);
                std::cout << "常驻进程：" << (running ? ("运行中（PID " + std::to_string(pid) + "）") : "已停止") << "\n";
                if (!data.value("hint", "").empty())
                    std::cout << "提示：" << data.value("hint", "") << "\n";
                return;
            }
            if (command.rfind("path ", 0) == 0)
            {
                std::cout << "全局命令：" << (data.value("enabled", true) ? "启用" : "禁用")
                          << "；软链：" << (data.value("registered", false) ? "已就绪" : "未就绪")
                          << "；PATH：" << (data.value("visible", false) ? "已生效" : "未在当前会话生效") << "\n";
                if (!data.value("link", "").empty())
                    std::cout << "入口路径：" << data.value("link", "") << "\n";
                if (!data.value("hint", "").empty())
                    std::cout << "提示：" << data.value("hint", "") << "\n";
                return;
            }
            if (command == "logs auth")
            {
                const auto& lines = data["lines"];
                if (lines.empty())
                {
                    std::cout << "暂无认证日志（" << data.value("date", "") << "）。\n";
                    return;
                }
                for (const auto& line : lines)
                    std::cout << line.get<std::string>() << "\n";
                return;
            }
            if (command == "logs events")
            {
                const auto& events = data["events"];
                if (events.empty())
                {
                    std::cout << "暂无故障与恢复事件记录。\n";
                    return;
                }
                for (const auto& ev : events)
                {
                    std::cout << ev.value("formatted_time", "") << "  [" << ev.value("kind", "") << "] "
                              << ev.value("title", "") << "\n";
                    const auto detail = ev.value("detail", "");
                    if (!detail.empty()) std::cout << "  " << detail << "\n";
                }
                return;
            }
            if (command == "uninstall")
            {
                if (data.value("cancelled", false)) std::cout << "已取消卸载。\n";
                else std::cout << "卸载完成。\n";
                return;
            }
            std::cout << data.dump(2) << '\n';
        }
    }

    int ReportUsageError(bool json)
    {
        if (json)
            return EmitJsonError("usage", "参数无效", 2);
        std::cerr << "参数无效。\n\n";
        Cli::PrintUsage(std::cerr);
        return 2;
    }

    int Run(const Cli::Parsed& parsed)
    {
        PrepareCliConsole();
        if (parsed.json || !isatty(STDIN_FILENO)) DisableCliSystemPrompts();
        const std::string& command = parsed.command;
        try
        {
            if (command == "version")
            {
                const Json data = {{"version", AppVersion::String}};
                if (parsed.json)
                    std::cout << Json{{"ok", true}, {"data", data}}.dump(-1, ' ', false, Json::error_handler_t::replace) << '\n';
                else
                    PrintHuman(command, data);
                return 0;
            }

            if (command == "diagnose")
            {
                if (parsed.json)
                {
                    const auto payload = Json::parse(Observation::DiagnoseJson(WiFiRecovery::Readiness));
                    std::cout << Json{{"ok", true}, {"data", payload}}.dump(-1, ' ', false, Json::error_handler_t::replace) << '\n';
                }
                else
                {
                    std::cout << Observation::Diagnose();
                }
                return 0;
            }

            if (command == "uninstall")
            {
                if (!parsed.yes)
                {
                    if (parsed.json || !isatty(STDIN_FILENO))
                        throw CommandError("confirmation_required", "非交互或 --json 卸载必须显式传入 --yes", 2);
                    std::cerr << "确定要从本机完全卸载 AutoSZUWeb 吗？将删除自启动、全局命令、配置、日志、密钥和程序本体。[y/N] " << std::flush;
                    std::string answer;
                    if (!std::getline(std::cin, answer) || (answer != "y" && answer != "Y"))
                    {
                        const Json data = {{"cancelled", true}};
                        PrintHuman(command, data);
                        return 0;
                    }
                }
                std::string error;
                if (!Uninstall::RemoveAll(error))
                    throw CommandError("uninstall_failed", error, 1);
                const Json data = {{"uninstalled", true}};
                if (parsed.json)
                    std::cout << Json{{"ok", true}, {"data", data}}.dump(-1, ' ', false, Json::error_handler_t::replace) << '\n';
                else
                    PrintHuman(command, data);
                return 0;
            }

            if (command.rfind("resident ", 0) == 0)
            {
                std::string error;
                if (command == "resident start")
                {
                    if (!Resident::Start(error)) throw CommandError("resident_start_failed", error);
                }
                else if (command == "resident stop")
                {
                    if (!Resident::Stop(error)) throw CommandError("resident_stop_failed", error);
                }
                else if (command == "resident restart")
                {
                    if (!Resident::Restart(error)) throw CommandError("resident_restart_failed", error);
                }
                const auto st = Resident::CheckStatus();
                const Json data = {
                    {"running", st.running},
                    {"owned", st.owned},
                    {"pid", st.pid},
                    {"hint", st.hint}
                };
                if (parsed.json)
                    std::cout << Json{{"ok", true}, {"data", data}}.dump(-1, ' ', false, Json::error_handler_t::replace) << '\n';
                else
                    PrintHuman(command, data);
                return 0;
            }

            // Data-touching commands coordinate with uninstall via the shared lifecycle lock.
            Runtime::LifecycleGuard lifecycle(GetUsersFolderPath(), Runtime::LifecycleAccess::Shared);
            if (!lifecycle.IsLocked())
                throw CommandError("lifecycle_busy", lifecycle.Error(), 3);

            Json data;
            if (command == "status")
            {
                data = BuildConfigSummary();
                const auto res = Resident::CheckStatus();
                data["version"] = AppVersion::String;
                data["running"] = res.running;
                data["owned"] = res.owned;
                data["pid"] = res.pid;
                if (!res.hint.empty()) data["running_hint"] = res.hint;
                data["global_cli"] = GlobalCli::Status();
            }
            else if (command == "config show")
            {
                data = BuildConfigSummary();
            }
            else if (command == "config compare-campus" || command == "config sync-campus")
            {
                const auto* embedded = std::getenv("AUTOSZUWEB_EMBEDDED");
                std::string card, password, error;
                if (!embedded || std::string(embedded) != "1" || !parsed.json || isatty(STDIN_FILENO) ||
                    !Cli::ReadPasswordLine(std::cin, card, error) ||
                    !Cli::ReadPasswordLine(std::cin, password, error) || std::cin.peek() != EOF)
                    throw CommandError("invalid_input", "无法核对本机校园网配置", 2);
                const auto path = RequireConfigPath();
                const bool apply = command == "config sync-campus";
                std::optional<Auth::Attempt> attempt;
                if (apply && !attempt.emplace(path.parent_path()).Acquired())
                    throw CommandError("busy", "正在认证，请稍后再更新", 75);
                using State = Settings::CampusPassword;
                switch (Settings::CheckCampusPassword(path, card, password, apply))
                {
                    case State::Matches: data = {{"comparison", "matches"}}; break;
                    case State::Differs: data = {{"comparison", "differs"}}; break;
                    case State::DifferentCard: data = {{"comparison", "different_card"}}; break;
                    case State::Updated: data = {{"comparison", "updated"}}; break;
                    default: throw CommandError("config_unavailable", "无法核对本机配置，请检查已保存的账号");
                }
            }
            else if (command == "config set-credentials")
            {
                EnsureSecureDataDir();
                std::string password, error;
                if (!Cli::ReadSecretPassword(parsed.passwordStdin, parsed.json, password, error))
                    throw CommandError("password_input", error, 2);
                Settings::PreferencesPatch emptyPatch;
                if (!Settings::SavePatch(GetConfigPath(), parsed.account, password, password, emptyPatch, error))
                    throw CommandError("config_save_failed", error);
                const auto res = Resident::CheckStatus();
                data = {
                    {"credentials_saved", true},
                    {"resident_running", res.running && res.owned}
                };
            }
            else if (command == "config auto-auth")
            {
                const fs::path configPath = RequireConfigPath();
                std::string error;
                if (!Config::WriteAutoAuthEnabled(configPath, parsed.autoAuthEnabled, error))
                    throw CommandError("config_save_failed", error);
                data = {{"auto_auth", parsed.autoAuthEnabled}};
            }
            else if (command == "auth")
            {
                data = RunAuthCommand(parsed);
            }
            else if (command.rfind("autostart ", 0) == 0)
            {
                if (command != "autostart status")
                {
                    const fs::path configPath = RequireConfigPath();
                    const bool enable = command == "autostart enable";
                    std::string error;
                    if (!Config::WriteAutoStartEnabled(configPath, enable, error))
                        throw CommandError("config_save_failed", error);
                    if (!ApplyAutoStart(enable, error))
                        throw CommandError("autostart_apply_failed", error);
                }
                data = {
                    {"enabled", Config::ReadAutoStartEnabled(GetConfigPath())},
                    {"registered", IsAutoStartRegistered()}
                };
            }
            else if (command == "path status")
            {
                data = GlobalCli::Status();
            }
            else if (command == "path enable" || command == "path disable")
            {
                EnsureSecureDataDir();
                std::string error;
                if (!GlobalCli::SetEnabled(command == "path enable", data, error))
                    throw CommandError("path_update_failed", error);
            }
            else if (command == "logs auth")
            {
                data = ReadAuthLog(parsed);
            }
            else if (command == "logs events")
            {
                data = ReadEventLog(parsed);
            }
            else
            {
                return ReportUsageError(parsed.json);
            }

            if (parsed.json)
                std::cout << Json{{"ok", true}, {"data", data}}.dump(-1, ' ', false, Json::error_handler_t::replace) << '\n';
            else
                PrintHuman(command, data);
            return 0;
        }
        catch (const CommandError& err)
        {
            if (parsed.json) return EmitJsonError(err.code, err.what(), err.exitCode);
            std::cerr << err.what() << '\n';
            return err.exitCode;
        }
        catch (const std::exception& err)
        {
            if (parsed.json) return EmitJsonError("operation_failed", err.what(), 1);
            std::cerr << err.what() << '\n';
            return 1;
        }
    }
}
