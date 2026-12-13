#include "app_version.h"
#include "cli.h"
#include "config.h"
#include "file_path.h"
#include "global_cli.h"
#include "json_store.h"
#include "resident.h"
#include "single_instance.h"
#include "sys.h"

#include <nlohmann/json.hpp>

#include <cerrno>
#include <csignal>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <sstream>
#include <string>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

namespace fs = std::filesystem;

namespace
{
    int failures = 0;

    void Check(bool ok, const std::string& label)
    {
        std::cout << (ok ? "[PASS] " : "[FAIL] ") << label << '\n';
        if (!ok) ++failures;
    }

    std::string ReadBytes(const fs::path& path)
    {
        std::ifstream input(path, std::ios::binary);
        return {std::istreambuf_iterator<char>(input), std::istreambuf_iterator<char>()};
    }

    void WriteBytes(const fs::path& path, const std::string& bytes)
    {
        fs::create_directories(path.parent_path());
        std::ofstream output(path, std::ios::binary | std::ios::trunc);
        output << bytes;
    }

    mode_t FileMode(const fs::path& path)
    {
        struct stat st{};
        return stat(path.c_str(), &st) == 0 ? (st.st_mode & 0777) : 0;
    }

    void TestCliParsing()
    {
        for (std::string operation : {"compare-campus", "sync-campus"})
        {
            const auto p = Cli::Parse({"--cli", "config", operation, "--json"});
            Check(p.action == Cli::Action::Command && p.json && p.command == "config " + operation &&
                p.account.empty() && p.password.empty() &&
                Cli::Parse({"--cli", "config", operation, "--account", "112233", "--json"}).action == Cli::Action::UsageError &&
                Cli::Parse({"--cli", "config", operation}).action == Cli::Action::UsageError,
                "campus comparison requires structured pipe input, never credentials as arguments");
        }
        Check(Cli::Parse({"--version"}).action == Cli::Action::Version,
              "cli: --version selects Version action");
        {
            const auto p = Cli::Parse({"status"});
            Check(p.action == Cli::Action::Command && p.command == "status" && !p.json,
                  "cli: status shorthand selects status command");
        }
        {
            const auto p = Cli::Parse({"status", "--json"});
            Check(p.action == Cli::Action::Command && p.command == "status" && p.json,
                  "cli: status --json enables JSON output");
        }
        {
            const auto p = Cli::Parse({"--diagnose", "--json"});
            Check(p.action == Cli::Action::Command && p.command == "diagnose" && p.json,
                  "cli: --diagnose --json selects structured diagnose command");
        }
        {
            const auto p = Cli::Parse({"--cli", "auth", "--saved", "--json"});
            Check(p.action == Cli::Action::Command && p.command == "auth" && p.saved && p.json,
                  "cli: --cli auth --saved --json parsed");
        }
        {
            const auto p = Cli::Parse({"--cli", "auth", "--saved", "--account", "1234"});
            Check(p.action == Cli::Action::UsageError,
                  "cli: --saved combined with --account is rejected");
        }
        {
            const auto p = Cli::Parse({"--cli", "auth", "--account", "20260001", "--password-stdin"});
            Check(p.action == Cli::Action::Command && p.command == "auth" &&
                  !p.saved && p.account == "20260001" && p.passwordStdin,
                  "cli: --cli auth --account with --password-stdin parsed");
        }
        {
            const auto p = Cli::Parse({"--cli", "config", "set-credentials", "--account", "20260001", "--password-stdin", "--json"});
            Check(p.action == Cli::Action::Command && p.command == "config set-credentials" &&
                  p.account == "20260001" && p.passwordStdin && p.json,
                  "cli: config set-credentials parsed");
        }
        {
            const auto on = Cli::Parse({"--cli", "config", "auto-auth", "on"});
            const auto off = Cli::Parse({"--cli", "config", "auto-auth", "off", "--json"});
            Check(on.action == Cli::Action::Command && on.command == "config auto-auth" && on.autoAuthEnabled &&
                  off.action == Cli::Action::Command && off.command == "config auto-auth" && !off.autoAuthEnabled && off.json,
                  "cli: config auto-auth on/off parsed");
        }
        {
            const auto p = Cli::Parse({"--cli", "autostart", "disable", "--json"});
            Check(p.action == Cli::Action::Command && p.command == "autostart disable" && p.json,
                  "cli: autostart disable parsed");
        }
        {
            const auto p = Cli::Parse({"--cli", "resident", "restart", "--json"});
            Check(p.action == Cli::Action::Command && p.command == "resident restart" && p.json,
                  "cli: resident restart parsed");
        }
        {
            const auto p = Cli::Parse({"--cli", "path", "disable"});
            Check(p.action == Cli::Action::Command && p.command == "path disable",
                  "cli: path disable parsed");
        }
        {
            const auto ok = Cli::Parse({"--cli", "logs", "auth", "--date", "2026-12-07", "--tail", "15", "--json"});
            const auto badDate = Cli::Parse({"--cli", "logs", "auth", "--date", "../2026-12-07"});
            const auto badTail = Cli::Parse({"--cli", "logs", "auth", "--tail", "0"});
            const auto ev = Cli::Parse({"--cli", "logs", "events", "--tail", "10"});
            Check(ok.action == Cli::Action::Command && ok.command == "logs auth" &&
                  ok.date == "2026-12-07" && ok.tail == 15 && ok.json &&
                  badDate.action == Cli::Action::UsageError &&
                  badTail.action == Cli::Action::UsageError &&
                  ev.action == Cli::Action::Command && ev.command == "logs events" && ev.tail == 10,
                  "cli: logs auth/events validate date and tail bounds");
        }
        {
            const auto u = Cli::Parse({"--cli", "uninstall", "--yes", "--json"});
            Check(u.action == Cli::Action::Command && u.command == "uninstall" && u.yes && u.json,
                  "cli: uninstall --yes --json parsed");
        }
        {
            const auto h = Cli::Parse({"--cli", "help", "config"});
            std::ostringstream out;
            Cli::PrintUsage(out, h.helpTopic);
            Check(h.action == Cli::Action::Help && h.helpTopic == "config" &&
                  out.str().find("set-credentials") != std::string::npos,
                  "cli: topic help renders config usage");
        }
    }

    void TestAutoStartConfig()
    {
        const fs::path config = GetConfigPath();
        WriteBytes(config, R"({"Account":"enc-a","Password":"enc-p","AutoAuth":true})");
        std::string error;
        Check(Config::ReadAutoStartEnabled(config), "autostart defaults to true when absent");
        Check(Config::WriteAutoStartEnabled(config, false, error) && !Config::ReadAutoStartEnabled(config),
              "autostart can be disabled in setting.json");
        Check(Config::ReadAutoAuthEnabled(config), "autostart update preserves AutoAuth");

        Check(ApplyAutoStart(true, error) && IsAutoStartRegistered(),
              "ApplyAutoStart(true) registers isolated LaunchAgent plist");
        Check(ApplyAutoStart(false, error) && !IsAutoStartRegistered(),
              "ApplyAutoStart(false) removes isolated LaunchAgent plist");
    }

    void TestGlobalCli(const fs::path& root)
    {
        const fs::path home = root / "home";
        fs::create_directories(home);
        setenv("AUTOSZUWEB_HOME_ROOT", home.c_str(), 1);
        setenv("SHELL", "/bin/zsh", 1);
        setenv("AUTOSZUWEB_ALLOW_TEST_CLI_TARGET", "1", 1);

        const fs::path profile = home / ".zprofile";
        WriteBytes(profile, "export EXISTING_VAR=1\n");
        chmod(profile.c_str(), 0644);

        nlohmann::json status;
        std::string error;
        Check(GlobalCli::SetEnabled(true, status, error) &&
              status.value("enabled", false) && status.value("registered", false),
              "global cli enables symlink and shell PATH snippet");
        const fs::path link = home / ".local" / "bin" / "AutoSZUWeb";
        Check(fs::is_symlink(link) && FileMode(profile) == 0644 &&
              ReadBytes(profile).find("EXISTING_VAR=1") != std::string::npos &&
              ReadBytes(profile).find("# >>> AutoSZUWeb CLI >>>") != std::string::npos,
              "global cli preserves existing profile content and mode");

        // Another binary in ~/.local/bin should keep PATH snippet intact on disable.
        const fs::path otherTool = home / ".local" / "bin" / "other-tool";
        WriteBytes(otherTool, "#!/bin/sh\n");
        Check(GlobalCli::SetEnabled(false, status, error) &&
              !status.value("enabled", true) && !fs::exists(fs::symlink_status(link)),
              "global cli disable removes owned symlink");
        Check(ReadBytes(profile).find("# >>> AutoSZUWeb CLI >>>") != std::string::npos,
              "global cli keeps shared PATH snippet while other tools exist in ~/.local/bin");

        // Disabled preference survives EnsureOnStartup().
        GlobalCli::EnsureOnStartup();
        Check(!fs::exists(fs::symlink_status(link)),
              "EnsureOnStartup respects explicit disabled preference");

        // Without other tools, disable cleans the snippet completely.
        fs::remove(otherTool);
        Check(GlobalCli::SetEnabled(true, status, error) &&
              GlobalCli::SetEnabled(false, status, error) &&
              ReadBytes(profile) == "export EXISTING_VAR=1\n",
              "global cli cleanly strips profile snippet when ~/.local/bin becomes empty");

        // Refuse to overwrite an unrelated file at ~/.local/bin/AutoSZUWeb.
        WriteBytes(link, "unrelated-user-script");
        Check(!GlobalCli::SetEnabled(true, status, error) &&
              ReadBytes(link) == "unrelated-user-script",
              "global cli refuses to clobber unrelated file in ~/.local/bin");
        fs::remove(link);

        // Existing profile that already configures ~/.local/bin is left untouched.
        const std::string preconfigured = "export PATH=\"$HOME/.local/bin:$PATH\"\n";
        WriteBytes(profile, preconfigured);
        Check(GlobalCli::SetEnabled(true, status, error) &&
              ReadBytes(profile) == preconfigured,
              "global cli does not duplicate PATH when profile already configures ~/.local/bin");
        Check(GlobalCli::SetEnabled(false, status, error) &&
              ReadBytes(profile) == preconfigured,
              "global cli disable preserves pre-existing ~/.local/bin config");

        // Fresh home without .zprofile creates it on enable and removes it on disable.
        fs::remove(profile);
        Check(GlobalCli::SetEnabled(true, status, error) && fs::exists(profile) &&
              GlobalCli::SetEnabled(false, status, error) && !fs::exists(profile),
              "global cli creates missing profile on enable and cleans it up on disable");
    }

    void TestResidentStatusAndStop()
    {
        const fs::path lockPath = GetConfigPath().parent_path() / "AutoSZUWeb.instance.lock";
        Check(!Resident::CheckStatus().running, "resident reports not running when lock absent");

        int ready[2];
        if (pipe(ready) != 0) { Check(false, "resident test pipe"); return; }
        const pid_t child = fork();
        if (child == 0)
        {
            close(ready[0]);
            Runtime::SingleInstanceGuard guard(lockPath);
            const char byte = guard.IsPrimary() ? 1 : 0;
            write(ready[1], &byte, 1);
            close(ready[1]);
            for (;;) pause();
        }
        close(ready[1]);
        char byte = 0;
        const bool started = child > 0 && read(ready[0], &byte, 1) == 1 && byte == 1;
        close(ready[0]);

        const auto st = Resident::CheckStatus();
        Check(started && st.running && st.owned && st.pid == child,
              "resident detects verified running child PID");

        std::string error;
        const bool stopped = Resident::Stop(error);
        if (child > 0)
        {
            if (!stopped) kill(child, SIGKILL);
            int status = 0;
            while (waitpid(child, &status, 0) < 0 && errno == EINTR) {}
        }
        Check(stopped && !Resident::CheckStatus().running,
              "resident stop terminates verified process cleanly");
    }
}

int main()
{
    const fs::path root = fs::temp_directory_path() / ("AutoSZU-CLI-" + std::to_string(getpid()));
    fs::create_directories(root);
    setenv("AUTOSZUWEB_DATA_ROOT", (root / "data").c_str(), 1);
    setenv("AUTOSZUWEB_DESKTOP_ROOT", (root / "desktop").c_str(), 1);
    setenv("AUTOSZUWEB_LAUNCH_AGENT_DIR", (root / "launch-agents").c_str(), 1);

    try
    {
        TestCliParsing();
        TestAutoStartConfig();
        TestGlobalCli(root);
        TestResidentStatusAndStop();
    }
    catch (const std::exception& ex)
    {
        std::cerr << "[FAIL] uncaught exception: " << ex.what() << '\n';
        ++failures;
    }

    std::error_code ec;
    fs::remove_all(root, ec);
    return failures == 0 ? 0 : 1;
}
