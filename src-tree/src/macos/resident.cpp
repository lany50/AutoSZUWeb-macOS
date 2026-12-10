#include "resident.h"

#include "config.h"
#include "file_path.h"
#include "sys.h"

#include <cerrno>
#include <chrono>
#include <climits>
#include <cstdlib>
#include <filesystem>
#include <string>
#include <thread>

#include <fcntl.h>
#include <libproc.h>
#include <spawn.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

extern char** environ;

namespace fs = std::filesystem;

namespace Resident
{
    namespace
    {
        const char* kLaunchAgentLabel = "com.autoszuweb.AutoSZUWeb";

        bool IsIsolatedEnvironment()
        {
            const char* data = std::getenv("AUTOSZUWEB_DATA_ROOT");
            const char* agents = std::getenv("AUTOSZUWEB_LAUNCH_AGENT_DIR");
            return (data && *data) || (agents && *agents);
        }

        fs::path LaunchAgentPlistPath()
        {
            if (const char* dir = std::getenv("AUTOSZUWEB_LAUNCH_AGENT_DIR"); dir && *dir)
                return fs::u8path(dir) / (std::string(kLaunchAgentLabel) + ".plist");
            const char* home = std::getenv("HOME");
            return (home && *home)
                ? fs::u8path(home) / "Library" / "LaunchAgents" / (std::string(kLaunchAgentLabel) + ".plist")
                : fs::path{};
        }

        bool RunLaunchctl(const std::vector<std::string>& args)
        {
            posix_spawn_file_actions_t actions;
            if (posix_spawn_file_actions_init(&actions) != 0) return false;
            posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
            posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);

            std::vector<char*> argv;
            argv.reserve(args.size() + 2);
            argv.push_back(const_cast<char*>("/bin/launchctl"));
            for (const auto& arg : args) argv.push_back(const_cast<char*>(arg.c_str()));
            argv.push_back(nullptr);

            pid_t child = -1;
            const int spawned = posix_spawn(&child, "/bin/launchctl", &actions, nullptr, argv.data(), environ);
            posix_spawn_file_actions_destroy(&actions);
            if (spawned != 0) return false;

            int status = 0;
            for (int attempt = 0; attempt < 100; ++attempt)
            {
                const auto result = waitpid(child, &status, WNOHANG);
                if (result == child) return WIFEXITED(status) && WEXITSTATUS(status) == 0;
                if (result < 0 && errno != EINTR) return false;
                std::this_thread::sleep_for(std::chrono::milliseconds(50));
            }
            return false;
        }

        bool SpawnDetached(const fs::path& executable, std::string& error)
        {
            const fs::path logs = GetConfigPath().parent_path() / "logs";
            std::error_code ec;
            fs::create_directories(logs, ec);
            const std::string outLog = (logs / "launchd.out.log").string();
            const std::string errLog = (logs / "launchd.err.log").string();

            posix_spawn_file_actions_t actions;
            if (posix_spawn_file_actions_init(&actions) != 0)
            {
                error = "无法初始化启动环境";
                return false;
            }
            posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
            posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, outLog.c_str(), O_WRONLY | O_CREAT | O_APPEND, 0600);
            posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, errLog.c_str(), O_WRONLY | O_CREAT | O_APPEND, 0600);

            posix_spawnattr_t attr;
            posix_spawnattr_init(&attr);
            short flags = 0;
#ifdef POSIX_SPAWN_SETSID
            flags |= POSIX_SPAWN_SETSID;
#endif
            posix_spawnattr_setflags(&attr, flags);

            const std::string execPath = executable.string();
            char* argv[] = {const_cast<char*>(execPath.c_str()), nullptr};
            pid_t child = -1;
            const int rc = posix_spawn(&child, execPath.c_str(), &actions, &attr, argv, environ);
            posix_spawnattr_destroy(&attr);
            posix_spawn_file_actions_destroy(&actions);
            if (rc != 0)
            {
                error = "无法启动后台进程";
                return false;
            }
            return true;
        }

        bool WaitForRunning(int timeoutMs)
        {
            const int steps = std::max(1, timeoutMs / 50);
            for (int i = 0; i < steps; ++i)
            {
                const auto st = CheckStatus();
                if (st.running && st.owned) return true;
                std::this_thread::sleep_for(std::chrono::milliseconds(50));
            }
            return false;
        }
    }

    Info CheckStatus()
    {
        Info info;
        const fs::path lockPath = GetConfigPath().parent_path() / "AutoSZUWeb.instance.lock";
        const int fd = open(lockPath.c_str(), O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
        if (fd < 0)
        {
            if (errno != ENOENT) info.hint = "无法读取实例锁文件";
            return info;
        }
        struct Close { int fd; ~Close() { close(fd); } } closer{fd};
        struct stat st{};
        if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_uid != geteuid() || st.st_nlink != 1)
        {
            info.hint = "实例锁归属或类型异常";
            return info;
        }
        if (flock(fd, LOCK_EX | LOCK_NB) == 0)
        {
            flock(fd, LOCK_UN);
            return info;
        }
        if (errno != EWOULDBLOCK && errno != EAGAIN)
        {
            info.hint = "无法检查实例锁状态";
            return info;
        }
        info.running = true;
        char bytes[64] = {};
        const auto count = pread(fd, bytes, sizeof(bytes) - 1, 0);
        char* end = nullptr;
        const long candidate = count > 0 ? std::strtol(bytes, &end, 10) : 0;
        char processPath[PROC_PIDPATHINFO_MAXSIZE] = {};
        struct proc_bsdinfo processInfo{};
        const bool validPid = candidate > 1 && candidate <= INT_MAX && candidate != getpid() &&
            end != bytes && (*end == '\0' || *end == '\n') &&
            proc_pidinfo(static_cast<pid_t>(candidate), PROC_PIDTBSDINFO, 0, &processInfo, sizeof(processInfo)) == sizeof(processInfo) &&
            processInfo.pbi_uid == geteuid() &&
            proc_pidpath(static_cast<pid_t>(candidate), processPath, sizeof(processPath)) > 0;
        const fs::path executable = validPid ? fs::path(processPath) : fs::path{};
        const bool owned = validPid && (executable == GetExecutablePath() ||
            (!IsIsolatedEnvironment() && executable == "/Applications/AutoSZUWeb.app/Contents/MacOS/AutoSZUWeb"));
        if (owned)
        {
            info.owned = true;
            info.pid = candidate;
        }
        else
        {
            info.hint = "实例锁已被其他进程占用";
        }
        return info;
    }

    bool Stop(std::string& error)
    {
        return StopBackgroundForUninstall(error);
    }

    bool Start(std::string& error)
    {
        error.clear();
        const auto current = CheckStatus();
        if (current.running)
        {
            if (current.owned) return true;
            error = current.hint.empty() ? "实例锁被未知进程占用" : current.hint;
            return false;
        }

        const fs::path configPath = GetConfigPath();
        std::error_code ec;
        if (!fs::is_regular_file(configPath, ec) || ec)
        {
            error = "尚未完成首次配置，请先在设置窗口或通过 --cli config set-credentials 配置账号";
            return false;
        }

        const fs::path executable = GetExecutablePath();
        if (executable.empty())
        {
            error = "无法确定当前程序路径";
            return false;
        }

        if (!IsIsolatedEnvironment() && Config::ReadAutoStartEnabled(configPath) && IsAutoStartRegistered())
        {
            const std::string domain = "gui/" + std::to_string(getuid());
            const fs::path plistPath = LaunchAgentPlistPath();
            if (!plistPath.empty() && RunLaunchctl({"bootstrap", domain, plistPath.string()}))
            {
                if (WaitForRunning(3000)) return true;
            }
        }

        if (!SpawnDetached(executable, error)) return false;
        if (!WaitForRunning(3000))
        {
            error = "后台进程启动超时，请检查日志";
            return false;
        }
        return true;
    }

    bool Restart(std::string& error)
    {
        if (!Stop(error)) return false;
        std::this_thread::sleep_for(std::chrono::milliseconds(150));
        return Start(error);
    }
}
