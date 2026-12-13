#include "cli.h"

#include <algorithm>
#include <array>
#include <cctype>
#include <cstring>
#include <iostream>
#include <ostream>
#include <unistd.h>
#ifdef __APPLE__
#include <readpassphrase.h>
#endif

namespace Cli
{
    namespace
    {
        bool IsOption(const std::string& argument)
        {
            return argument.size() >= 2 && argument[0] == '-';
        }

        bool EqualsIgnoreCase(const std::string& text, const char* literal)
        {
            if (text.size() != std::string(literal).size())
                return false;
            for (size_t i = 0; i < text.size(); ++i)
            {
                char c = text[i];
                if (c >= 'A' && c <= 'Z')
                    c = static_cast<char>(c - 'A' + 'a');
                if (c != literal[i])
                    return false;
            }
            return true;
        }

        bool ValidAccount(const std::string& account)
        {
            return !account.empty() && account.size() <= 128 &&
                std::none_of(account.begin(), account.end(), [](unsigned char ch) {
                    return ch <= 0x20 || ch == 0x7f;
                });
        }

        bool ValidPassword(const std::string& password)
        {
            return !password.empty() && password.size() <= 512 &&
                std::none_of(password.begin(), password.end(), [](unsigned char ch) {
                    return ch < 0x20 || ch == 0x7f;
                });
        }

        bool ValidDate(const std::string& date)
        {
            if (date.size() != 10 || date[4] != '-' || date[7] != '-') return false;
            for (size_t i = 0; i < date.size(); ++i)
            {
                if (i == 4 || i == 7) continue;
                if (!std::isdigit(static_cast<unsigned char>(date[i]))) return false;
            }
            const int month = std::stoi(date.substr(5, 2));
            const int day = std::stoi(date.substr(8, 2));
            return month >= 1 && month <= 12 && day >= 1 && day <= 31;
        }

        bool ParseTail(const std::string& value, size_t& out)
        {
            if (value.empty() || value.size() > 4) return false;
            for (char ch : value)
                if (!std::isdigit(static_cast<unsigned char>(ch))) return false;
            const unsigned long parsed = std::stoul(value);
            if (parsed < 1 || parsed > 200) return false;
            out = static_cast<size_t>(parsed);
            return true;
        }

        void ClearBuffer(char* buffer, size_t size)
        {
            volatile char* bytes = buffer;
            while (size--) *bytes++ = 0;
        }

        bool ConsumeTrailingJson(const std::vector<std::string>& args, size_t index, Parsed& parsed)
        {
            if (index == args.size()) return true;
            if (index + 1 == args.size() && args[index] == "--json")
            {
                parsed.json = true;
                return true;
            }
            return false;
        }

        Parsed ParseSubcommand(const std::vector<std::string>& args)
        {
            Parsed parsed;
            if (args.empty())
            {
                parsed.action = Action::UsageError;
                return parsed;
            }
            // Allow --json anywhere to keep error reporting consistent in UsageError too.
            for (const auto& arg : args)
                if (arg == "--json") parsed.json = true;

            const std::string& head = args[0];
            if (head == "help")
            {
                if (args.size() == 1)
                {
                    parsed.action = Action::Help;
                    parsed.helpTopic = "cli";
                    return parsed;
                }
                if (args.size() == 2 && (args[1] == "config" || args[1] == "auth" ||
                    args[1] == "resident" || args[1] == "autostart" ||
                    args[1] == "path" || args[1] == "logs" || args[1] == "diagnose"))
                {
                    parsed.action = Action::Help;
                    parsed.helpTopic = args[1];
                    return parsed;
                }
                parsed.action = Action::UsageError;
                return parsed;
            }

            if (head == "version" || head == "status" || head == "diagnose")
            {
                parsed.json = false;
                if (!ConsumeTrailingJson(args, 1, parsed))
                {
                    parsed.action = Action::UsageError;
                    return parsed;
                }
                parsed.action = Action::Command;
                parsed.command = head;
                return parsed;
            }

            if (head == "auth")
            {
                parsed.json = false;
                for (size_t i = 1; i < args.size(); ++i)
                {
                    if (args[i] == "--saved")
                        parsed.saved = true;
                    else if (args[i] == "--password-stdin")
                        parsed.passwordStdin = true;
                    else if (args[i] == "--json")
                        parsed.json = true;
                    else if (args[i] == "--account" && i + 1 < args.size())
                        parsed.account = args[++i];
                    else
                    {
                        parsed.action = Action::UsageError;
                        return parsed;
                    }
                }
                if (parsed.saved && (!parsed.account.empty() || parsed.passwordStdin))
                {
                    parsed.action = Action::UsageError;
                    return parsed;
                }
                if (!parsed.saved && !ValidAccount(parsed.account))
                {
                    parsed.action = Action::UsageError;
                    return parsed;
                }
                parsed.action = Action::Command;
                parsed.command = "auth";
                return parsed;
            }

            if (head == "config" && args.size() >= 2)
            {
                parsed.json = false;
                // Private host operations. Both fields must arrive on stdin.
                if (args[1] == "compare-campus" || args[1] == "sync-campus")
                {
                    parsed.json = true;
                    if (args.size() != 3 || args[2] != "--json")
                    {
                        parsed.action = Action::UsageError;
                        return parsed;
                    }
                    parsed.action = Action::Command;
                    parsed.command = "config " + args[1];
                    return parsed;
                }
                if (args[1] == "show")
                {
                    if (!ConsumeTrailingJson(args, 2, parsed))
                    {
                        parsed.action = Action::UsageError;
                        return parsed;
                    }
                    parsed.action = Action::Command;
                    parsed.command = "config show";
                    return parsed;
                }
                if (args[1] == "auto-auth" && args.size() >= 3)
                {
                    if (EqualsIgnoreCase(args[2], "on") || EqualsIgnoreCase(args[2], "true"))
                        parsed.autoAuthEnabled = true;
                    else if (EqualsIgnoreCase(args[2], "off") || EqualsIgnoreCase(args[2], "false"))
                        parsed.autoAuthEnabled = false;
                    else
                    {
                        parsed.action = Action::UsageError;
                        return parsed;
                    }
                    if (!ConsumeTrailingJson(args, 3, parsed))
                    {
                        parsed.action = Action::UsageError;
                        return parsed;
                    }
                    parsed.action = Action::Command;
                    parsed.command = "config auto-auth";
                    return parsed;
                }
                if (args[1] == "set-credentials")
                {
                    for (size_t i = 2; i < args.size(); ++i)
                    {
                        if (args[i] == "--account" && i + 1 < args.size())
                            parsed.account = args[++i];
                        else if (args[i] == "--password-stdin")
                            parsed.passwordStdin = true;
                        else if (args[i] == "--json")
                            parsed.json = true;
                        else
                        {
                            parsed.action = Action::UsageError;
                            return parsed;
                        }
                    }
                    if (!ValidAccount(parsed.account))
                    {
                        parsed.action = Action::UsageError;
                        return parsed;
                    }
                    parsed.action = Action::Command;
                    parsed.command = "config set-credentials";
                    return parsed;
                }
                parsed.action = Action::UsageError;
                return parsed;
            }

            if (head == "autostart" && args.size() >= 2 &&
                (args[1] == "status" || args[1] == "enable" || args[1] == "disable"))
            {
                parsed.json = false;
                if (!ConsumeTrailingJson(args, 2, parsed))
                {
                    parsed.action = Action::UsageError;
                    return parsed;
                }
                parsed.action = Action::Command;
                parsed.command = "autostart " + args[1];
                return parsed;
            }

            if (head == "resident" && args.size() >= 2 &&
                (args[1] == "status" || args[1] == "start" || args[1] == "stop" || args[1] == "restart"))
            {
                parsed.json = false;
                if (!ConsumeTrailingJson(args, 2, parsed))
                {
                    parsed.action = Action::UsageError;
                    return parsed;
                }
                parsed.action = Action::Command;
                parsed.command = "resident " + args[1];
                return parsed;
            }

            if (head == "path" && args.size() >= 2 &&
                (args[1] == "status" || args[1] == "enable" || args[1] == "disable"))
            {
                parsed.json = false;
                if (!ConsumeTrailingJson(args, 2, parsed))
                {
                    parsed.action = Action::UsageError;
                    return parsed;
                }
                parsed.action = Action::Command;
                parsed.command = "path " + args[1];
                return parsed;
            }

            if (head == "logs" && args.size() >= 2 && (args[1] == "auth" || args[1] == "events"))
            {
                parsed.json = false;
                for (size_t i = 2; i < args.size(); ++i)
                {
                    if (args[i] == "--tail" && i + 1 < args.size())
                    {
                        if (!ParseTail(args[++i], parsed.tail))
                        {
                            parsed.action = Action::UsageError;
                            return parsed;
                        }
                    }
                    else if (args[1] == "auth" && args[i] == "--date" && i + 1 < args.size())
                    {
                        parsed.date = args[++i];
                        if (!ValidDate(parsed.date))
                        {
                            parsed.action = Action::UsageError;
                            return parsed;
                        }
                    }
                    else if (args[i] == "--json")
                    {
                        parsed.json = true;
                    }
                    else
                    {
                        parsed.action = Action::UsageError;
                        return parsed;
                    }
                }
                parsed.action = Action::Command;
                parsed.command = "logs " + args[1];
                return parsed;
            }

            if (head == "uninstall")
            {
                parsed.json = false;
                for (size_t i = 1; i < args.size(); ++i)
                {
                    if (args[i] == "--yes") parsed.yes = true;
                    else if (args[i] == "--json") parsed.json = true;
                    else
                    {
                        parsed.action = Action::UsageError;
                        return parsed;
                    }
                }
                parsed.action = Action::Command;
                parsed.command = "uninstall";
                return parsed;
            }

            parsed.action = Action::UsageError;
            return parsed;
        }
    }

    Parsed Parse(const std::vector<std::string>& args)
    {
        Parsed parsed;
        if (args.empty())
        {
            parsed.action = Action::NormalStartup;
            return parsed;
        }

        if (args[0] == "--cli")
        {
            std::vector<std::string> sub(args.begin() + 1, args.end());
            return ParseSubcommand(sub);
        }

        if (args.size() == 1)
        {
            if (args[0] == "--uninstall")
                parsed.action = Action::Uninstall;
            else if (args[0] == "--version")
                parsed.action = Action::Version;
            else if (args[0] == "status")
            {
                parsed.action = Action::Command;
                parsed.command = "status";
            }
            else if (args[0] == "--login")
                parsed.action = Action::InteractiveAuth;
            else if (args[0] == "--diagnose")
                parsed.action = Action::Diagnose;
            else if (args[0] == "--diagnose-window")
                parsed.action = Action::DiagnoseWindow;
            else if (args[0] == "--settings")
                parsed.action = Action::SettingsWindow;
            else if (args[0] == "--history")
                parsed.action = Action::HistoryWindow;
            else if (args[0] == "--help" || args[0] == "-h")
                parsed.action = Action::Help;
            else
                parsed.action = Action::UsageError;
            return parsed;
        }

        if (args.size() == 2 && args[0] == "status" && args[1] == "--json")
        {
            parsed.action = Action::Command;
            parsed.command = "status";
            parsed.json = true;
            return parsed;
        }

        if (args.size() == 2 && args[0] == "--diagnose" && args[1] == "--json")
        {
            parsed.action = Action::Command;
            parsed.command = "diagnose";
            parsed.json = true;
            return parsed;
        }

        if (args.size() == 2 && (args[0] == "--login" || args[0] == "--password-stdin"))
        {
            parsed.action = ValidAccount(args[1]) && !IsOption(args[1])
                ? (args[0] == "--login" ? Action::InteractiveAuth : Action::PasswordStdinAuth)
                : Action::UsageError;
            parsed.account = args[1];
            return parsed;
        }

        if (args.size() == 2 && args[0] == "--auto")
        {
            if (EqualsIgnoreCase(args[1], "true"))
            {
                parsed.action = Action::SetAutoAuth;
                parsed.autoAuthEnabled = true;
            }
            else if (EqualsIgnoreCase(args[1], "false"))
            {
                parsed.action = Action::SetAutoAuth;
                parsed.autoAuthEnabled = false;
            }
            else
                parsed.action = Action::UsageError;
            return parsed;
        }

        if (args.size() == 2 && !IsOption(args[0]) && !IsOption(args[1]))
        {
            parsed.action = Action::OneShotAuth;
            parsed.account = args[0];
            parsed.password = args[1];
            return parsed;
        }

        parsed.action = Action::UsageError;
        return parsed;
    }

    bool ReadPasswordLine(std::istream& input, std::string& password, std::string& error)
    {
        error.clear();
        password.clear();
        char ch = 0;
        bool tooLong = false;
        while (input.get(ch) && ch != '\n')
        {
            if (password.size() < 513) password.push_back(ch);
            else tooLong = true;
        }
        if (!password.empty() && password.back() == '\r') password.pop_back();
        if (input.bad() || tooLong || !ValidPassword(password))
        {
            password.clear();
            error = "无法读取有效密码，请提供一行 1～512 字节且不含控制字符的密码";
            return false;
        }
        return true;
    }

    bool ReadSecretPassword(bool passwordStdin, bool jsonOutput,
                            std::string& password, std::string& error)
    {
        error.clear();
        password.clear();
        if (passwordStdin)
        {
            if (isatty(STDIN_FILENO))
            {
                error = "请通过管道或重定向向 --password-stdin 提供一行密码";
                return false;
            }
            return ReadPasswordLine(std::cin, password, error);
        }
        if (jsonOutput || !isatty(STDIN_FILENO))
        {
            error = "非交互或 --json 模式下请配合 --password-stdin 提供密码";
            return false;
        }
#ifdef __APPLE__
        std::array<char, 4096> buffer{};
        const bool read = readpassphrase("校园网密码：", buffer.data(), buffer.size(), RPP_REQUIRE_TTY) != nullptr;
        if (read) password = buffer.data();
        ClearBuffer(buffer.data(), buffer.size());
        if (!read || !ValidPassword(password))
        {
            password.clear();
            error = "无法读取有效终端密码，可使用 --password-stdin";
            return false;
        }
        return true;
#else
        error = "当前平台请使用 --password-stdin 提供密码";
        return false;
#endif
    }

    bool ReadLoginCredentials(const Parsed& parsed, std::string& account,
                              std::string& password, std::string& error)
    {
        error.clear();
        account = parsed.account;
        password.clear();
        if (parsed.action == Action::OneShotAuth)
        {
            password = parsed.password;
            return true;
        }
        if (parsed.action == Action::PasswordStdinAuth)
        {
            if (!ValidAccount(account)) { error = "账号格式无效"; return false; }
            return ReadPasswordLine(std::cin, password, error);
        }
        if (parsed.action != Action::InteractiveAuth)
        {
            error = "当前命令无需读取登录凭据";
            return false;
        }
#ifdef __APPLE__
        std::array<char, 4096> buffer{};
        if (account.empty())
        {
            if (!readpassphrase("校园网账号：", buffer.data(), buffer.size(), RPP_ECHO_ON | RPP_REQUIRE_TTY))
            { error = "无法读取终端账号，可使用 --password-stdin 账号"; return false; }
            account = buffer.data();
            ClearBuffer(buffer.data(), buffer.size());
        }
        if (!ValidAccount(account)) { error = "账号格式无效"; return false; }
        const bool read = readpassphrase("校园网密码：", buffer.data(), buffer.size(), RPP_REQUIRE_TTY) != nullptr;
        if (read) password = buffer.data();
        ClearBuffer(buffer.data(), buffer.size());
        if (!read || !ValidPassword(password))
        {
            password.clear();
            error = "无法读取有效终端密码，可使用 --password-stdin 账号";
            return false;
        }
        return true;
#else
        error = "当前平台请使用 --password-stdin 账号读取密码";
        return false;
#endif
    }

    void PrintUsage(std::ostream& output, const std::string& topic)
    {
        if (topic == "config")
        {
            output
                << "用法:\n"
                << "  AutoSZUWeb --cli config show [--json]\n"
                << "  AutoSZUWeb --cli config set-credentials --account 卡号 [--password-stdin] [--json]\n"
                << "  AutoSZUWeb --cli config auto-auth on|off [--json]\n";
            return;
        }
        if (topic == "auth")
        {
            output
                << "用法:\n"
                << "  AutoSZUWeb --cli auth --saved [--json]\n"
                << "  AutoSZUWeb --cli auth --account 卡号 [--password-stdin] [--json]\n";
            return;
        }
        if (topic == "resident")
        {
            output
                << "用法:\n"
                << "  AutoSZUWeb --cli resident status|start|stop|restart [--json]\n";
            return;
        }
        if (topic == "autostart")
        {
            output
                << "用法:\n"
                << "  AutoSZUWeb --cli autostart status|enable|disable [--json]\n";
            return;
        }
        if (topic == "path")
        {
            output
                << "用法:\n"
                << "  AutoSZUWeb --cli path status|enable|disable [--json]\n";
            return;
        }
        if (topic == "logs")
        {
            output
                << "用法:\n"
                << "  AutoSZUWeb --cli logs auth [--date YYYY-MM-DD] [--tail N] [--json]\n"
                << "  AutoSZUWeb --cli logs events [--tail N] [--json]\n";
            return;
        }
        if (topic == "diagnose")
        {
            output
                << "用法:\n"
                << "  AutoSZUWeb --diagnose [--json]\n"
                << "  AutoSZUWeb --cli diagnose [--json]\n";
            return;
        }

        output
            << "用法: AutoSZUWeb [选项 | status | --cli <子命令>]\n"
            << "\n"
            << "常用命令:\n"
            << "  (无参数)        启动菜单栏常驻模式：自动监测网络并认证\n"
            << "  status [--json] 查看版本、配置、后台运行、登录自启与终端命令状态\n"
            << "  --diagnose [--json]\n"
            << "                  只读诊断物理网络、DNS、校园门户与代理路径，不提交凭据\n"
            << "  --version       显示当前版本号\n"
            << "  --login [卡号]  终端交互认证一次，密码隐藏输入\n"
            << "  --password-stdin 卡号\n"
            << "                  从标准输入读取一行密码并认证一次\n"
            << "  --auto true|false\n"
            << "                  开启或关闭后台自动认证\n"
            << "  --settings      打开账号与监测设置窗口\n"
            << "  --history       打开最近故障与恢复窗口\n"
            << "  --diagnose-window\n"
            << "                  打开只读诊断窗口\n"
            << "  --uninstall     确认后从本机完全卸载\n"
            << "  --help, -h      显示本帮助\n"
            << "\n"
            << "终端子命令（所有操作支持 --json）:\n"
            << "  --cli status                       查看完整状态\n"
            << "  --cli diagnose                     只读网络与代理诊断\n"
            << "  --cli version                      查看版本\n"
            << "  --cli config show                  查看配置摘要（不含密码）\n"
            << "  --cli config set-credentials --account 卡号 [--password-stdin]\n"
            << "                                     保存或更新加密凭据\n"
            << "  --cli config auto-auth on|off      开关后台自动认证\n"
            << "  --cli auth --saved                 使用已保存凭据执行一次验证认证\n"
            << "  --cli auth --account 卡号 [--password-stdin]\n"
            << "                                     使用指定账号执行一次验证认证\n"
            << "  --cli resident status|start|stop|restart\n"
            << "                                     查看或启停菜单栏常驻进程\n"
            << "  --cli autostart status|enable|disable\n"
            << "                                     查看或开关登录自启动\n"
            << "  --cli path status|enable|disable   查看或开关全局终端命令入口\n"
            << "  --cli logs auth [--date YYYY-MM-DD] [--tail N]\n"
            << "                                     查看认证日志尾部\n"
            << "  --cli logs events [--tail N]       查看最近故障与恢复事件\n"
            << "  --cli uninstall [--yes]            从终端完全卸载\n"
            << "  --cli help [分组]                  查看子命令帮助\n";
    }
}
