#include "global_cli.h"

#include "file_path.h"
#include "json_store.h"
#include "sys.h"

#include <cerrno>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <pwd.h>
#include <random>
#include <sstream>
#include <string>
#include <system_error>
#include <vector>

#include <fcntl.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <unistd.h>

namespace fs = std::filesystem;

namespace GlobalCli
{
    namespace
    {
        const std::string kSnippet =
            "# >>> AutoSZUWeb CLI >>>\n"
            "case \":$PATH:\" in *\":$HOME/.local/bin:\"*) ;;\n"
            "  *) export PATH=\"${PATH:+$PATH:}$HOME/.local/bin\" ;;\n"
            "esac\n"
            "# <<< AutoSZUWeb CLI <<<\n";

        fs::path StatePath()
        {
            return GetConfigPath().parent_path() / "cli-path.json";
        }

        fs::path ResolveHome()
        {
            const char* dataOverride = std::getenv("AUTOSZUWEB_DATA_ROOT");
            const char* homeOverride = std::getenv("AUTOSZUWEB_HOME_ROOT");
            if (dataOverride && *dataOverride && homeOverride && *homeOverride)
                return fs::u8path(homeOverride);
            const char* home = std::getenv("HOME");
            return (home && *home) ? fs::u8path(home) : fs::path{};
        }

        fs::path ResolveShellProfile(const fs::path& home)
        {
            const char* shell = std::getenv("SHELL");
            if (!shell || !*shell)
            {
                const auto* user = getpwuid(getuid());
                if (user) shell = user->pw_shell;
            }
            if (!shell || !*shell) return {};
            const auto name = fs::path(shell).filename();
            if (name == "zsh")
            {
                const char* zdotdir = std::getenv("ZDOTDIR");
                const char* dataOverride = std::getenv("AUTOSZUWEB_DATA_ROOT");
                const char* homeOverride = std::getenv("AUTOSZUWEB_HOME_ROOT");
                const bool isolated = dataOverride && *dataOverride && homeOverride && *homeOverride;
                const fs::path base = (!isolated && zdotdir && *zdotdir) ? fs::u8path(zdotdir) : home;
                return base / ".zprofile";
            }
            if (name == "bash")
            {
                for (const auto* candidate : {".bash_profile", ".bash_login", ".profile"})
                {
                    std::error_code ec;
                    if (fs::exists(home / candidate, ec)) return home / candidate;
                }
                return home / ".bash_profile";
            }
            return {};
        }

        bool ReadProfileFile(const fs::path& path, std::string& contents, mode_t& mode, std::string& error)
        {
            contents.clear();
            mode = 0644;
            std::error_code ec;
            const auto status = fs::symlink_status(path, ec);
            if (status.type() == fs::file_type::not_found) return true;
            if (ec) { error = "无法检查 shell 配置文件状态"; return false; }
            if (status.type() != fs::file_type::regular)
            {
                error = "shell 配置文件不是普通文件：" + path.u8string();
                return false;
            }
            struct stat info{};
            if (lstat(path.c_str(), &info) != 0 || info.st_uid != geteuid())
            {
                error = "shell 配置文件归属异常：" + path.u8string();
                return false;
            }
            mode = info.st_mode & 0777;
            std::ifstream input(path, std::ios::binary);
            if (!input) { error = "无法读取 shell 配置文件：" + path.u8string(); return false; }
            contents.assign(std::istreambuf_iterator<char>(input), std::istreambuf_iterator<char>());
            return true;
        }

        bool WriteProfileAtomic(const fs::path& path, const std::string& contents, mode_t mode, std::string& error)
        {
            std::error_code ec;
            if (!path.parent_path().empty()) fs::create_directories(path.parent_path(), ec);
            if (ec) { error = "无法创建 shell 配置目录"; return false; }

            std::string pattern = path.string() + ".autoszuweb.XXXXXX";
            std::vector<char> tempName(pattern.begin(), pattern.end());
            tempName.push_back('\0');
            const int fd = mkstemp(tempName.data());
            if (fd < 0) { error = "无法创建 shell 配置临时文件"; return false; }
            bool ok = fchmod(fd, mode) == 0 && fcntl(fd, F_SETFD, FD_CLOEXEC) == 0;
            size_t offset = 0;
            while (ok && offset < contents.size())
            {
                const auto written = write(fd, contents.data() + offset, contents.size() - offset);
                if (written < 0 && errno == EINTR) continue;
                if (written <= 0) { ok = false; break; }
                offset += static_cast<size_t>(written);
            }
            if (ok) ok = fsync(fd) == 0;
            if (close(fd) != 0) ok = false;
            if (ok) ok = rename(tempName.data(), path.c_str()) == 0;
            if (!ok)
            {
                unlink(tempName.data());
                error = "无法写入 shell 配置文件：" + path.u8string();
                return false;
            }
            return true;
        }

        fs::path ResolveOnPath()
        {
            const char* variable = std::getenv("PATH");
            std::istringstream stream(variable ? variable : "");
            std::string entry;
            while (std::getline(stream, entry, ':'))
            {
                if (entry.empty()) continue;
                const auto candidate = fs::u8path(entry) / "AutoSZUWeb";
                std::error_code ec;
                if (fs::is_regular_file(candidate, ec) && !ec && access(candidate.c_str(), X_OK) == 0)
                {
                    const auto resolved = fs::canonical(candidate, ec);
                    return ec ? candidate : resolved;
                }
            }
            return {};
        }

        bool IsValidAppTarget(const fs::path& target)
        {
            if (const char* allow = std::getenv("AUTOSZUWEB_ALLOW_TEST_CLI_TARGET"); allow && std::string(allow) == "1")
                return !target.empty();
            const auto parent = target.parent_path();
            if (parent.filename() != "MacOS" ||
                parent.parent_path().filename() != "Contents" ||
                parent.parent_path().parent_path().extension() != ".app")
                return false;
            if (target.u8string().find("/AppTranslocation/") != std::string::npos)
                return false;
            struct statfs volume{};
            if (statfs(target.c_str(), &volume) != 0 || (volume.f_flags & MNT_RDONLY))
                return false;
            return true;
        }

        nlohmann::json BuildStatus(const nlohmann::json& state, const fs::path& home,
                                   const fs::path& target, const std::string& extraHint = {})
        {
            const fs::path link = home.empty() ? fs::path{} : (home / ".local" / "bin" / "AutoSZUWeb");
            std::error_code ec;
            const bool registered = !link.empty() && !target.empty() && fs::equivalent(link, target, ec) && !ec;
            const fs::path resolved = ResolveOnPath();
            const bool visible = !target.empty() && !resolved.empty() && fs::equivalent(resolved, target, ec) && !ec;
            const bool enabled = state.is_object() && state.contains("enabled") && state["enabled"].is_boolean()
                ? state["enabled"].get<bool>() : true;
            std::string hint = extraHint;
            if (hint.empty() && enabled && registered && !visible)
            {
                hint = resolved.empty()
                    ? "重新打开终端后即可直接运行 AutoSZUWeb"
                    : "PATH 中存在优先的同名命令：" + resolved.u8string();
            }
            return {
                {"enabled", enabled},
                {"registered", registered},
                {"visible", visible},
                {"link", link.u8string()},
                {"target", target.u8string()},
                {"resolved", resolved.u8string()},
                {"profile", state.is_object() ? state.value("profile", std::string{}) : std::string{}},
                {"hint", hint}
            };
        }

        bool RemoveOwnedEntries(nlohmann::json& state, const fs::path& home,
                                const fs::path& target, std::string& error)
        {
            if (home.empty()) return true;
            const fs::path link = home / ".local" / "bin" / "AutoSZUWeb";
            const fs::path owned = fs::u8path(state.value("link_target", std::string{}));
            const fs::path previous = fs::u8path(state.value("link_previous_target", std::string{}));

            std::error_code ec;
            if (fs::is_symlink(link, ec) && !ec)
            {
                const auto current = fs::read_symlink(link, ec);
                if (!ec && !current.empty() &&
                    (current == owned || current == previous || (!target.empty() && current == target)))
                {
                    fs::remove(link, ec);
                    if (ec)
                    {
                        error = "无法删除终端命令软链：" + link.u8string();
                        return false;
                    }
                }
            }
            state.erase("link_target");
            state.erase("link_previous_target");

            const fs::path profile = fs::u8path(state.value("profile", std::string{}));
            const std::string fragment = state.value("profile_fragment", std::string{});
            if (!profile.empty() && !fragment.empty())
            {
                std::error_code binEc;
                const bool sharedBin = fs::exists(link.parent_path(), binEc) && !binEc &&
                    !fs::is_empty(link.parent_path(), binEc) && !binEc;
                if (!sharedBin)
                {
                    std::string contents;
                    mode_t mode = 0644;
                    std::string readErr;
                    if (ReadProfileFile(profile, contents, mode, readErr))
                    {
                        const auto pos = contents.find(fragment);
                        if (pos != std::string::npos)
                        {
                            contents.erase(pos, fragment.size());
                            if (contents.empty() && state.value("profile_created", false))
                            {
                                fs::remove(profile, ec);
                            }
                            else
                            {
                                std::string writeErr;
                                WriteProfileAtomic(profile, contents, mode, writeErr);
                            }
                        }
                    }
                }
                state.erase("profile");
                state.erase("profile_fragment");
                state.erase("profile_created");
            }
            return true;
        }
    }

    nlohmann::json Status()
    {
        nlohmann::json state = nlohmann::json::object();
        JsonStore::Read(StatePath(), state);
        return BuildStatus(state, ResolveHome(), GetExecutablePath());
    }

    bool SetEnabled(bool enabled, nlohmann::json& statusOut, std::string& error)
    {
        error.clear();
        const fs::path home = ResolveHome();
        if (home.empty())
        {
            error = "无法确定用户主目录";
            return false;
        }
        const fs::path target = GetExecutablePath();
        if (target.empty())
        {
            error = "无法确定当前程序路径";
            return false;
        }
        if (enabled && !IsValidAppTarget(target))
        {
            error = "请将 AutoSZUWeb.app 移至本地可写目录（如 /Applications）后再启用全局命令";
            return false;
        }

        std::string extraHint;
        nlohmann::json finalState = nlohmann::json::object();
        const bool updated = JsonStore::Update(StatePath(), true, [&](nlohmann::json& state, std::string& issue) {
            if (!state.is_object()) state = nlohmann::json::object();
            if (!enabled)
            {
                if (!RemoveOwnedEntries(state, home, target, issue)) return false;
                state["enabled"] = false;
                finalState = state;
                return true;
            }

            const fs::path link = home / ".local" / "bin" / "AutoSZUWeb";
            const fs::path owned = fs::u8path(state.value("link_target", std::string{}));
            const fs::path previous = fs::u8path(state.value("link_previous_target", std::string{}));
            std::error_code ec;
            const bool alreadyPoints = fs::equivalent(link, target, ec) && !ec;
            if (!alreadyPoints)
            {
                const auto st = fs::symlink_status(link, ec);
                fs::path current;
                if (!ec && st.type() == fs::file_type::symlink)
                    current = fs::read_symlink(link, ec);
                if (st.type() != fs::file_type::not_found &&
                    (current.empty() || (current != owned && current != previous)))
                {
                    issue = "用户 bin 目录已有其他同名入口：" + link.u8string();
                    return false;
                }
                fs::create_directories(link.parent_path(), ec);
                if (ec)
                {
                    issue = "无法创建目录：" + link.parent_path().u8string();
                    return false;
                }
                std::random_device rd;
                const fs::path staged = link.parent_path() /
                    (".AutoSZUWeb." + std::to_string(getpid()) + "." + std::to_string(rd()));
                fs::create_symlink(target, staged, ec);
                if (ec)
                {
                    issue = "无法创建命令软链：" + link.u8string();
                    return false;
                }
                if (rename(staged.c_str(), link.c_str()) != 0)
                {
                    fs::remove(staged, ec);
                    issue = "无法更新命令软链：" + link.u8string();
                    return false;
                }
                state["link_target"] = target.u8string();
                state.erase("link_previous_target");
            }
            else
            {
                state["link_target"] = target.u8string();
            }

            const fs::path profile = ResolveShellProfile(home);
            if (!profile.empty())
            {
                std::string contents;
                mode_t mode = 0644;
                if (!ReadProfileFile(profile, contents, mode, issue)) return false;
                if (contents.find(kSnippet) == std::string::npos)
                {
                    if (contents.find("# >>> AutoSZUWeb CLI >>>") != std::string::npos)
                    {
                        extraHint = "shell 配置中的 AutoSZUWeb PATH 片段已被手动修改，保持原样";
                    }
                    else if (contents.find(".local/bin") != std::string::npos)
                    {
                        // User's shell profile already configures ~/.local/bin; leave it untouched.
                    }
                    else
                    {
                        const bool existed = fs::exists(profile, ec) && !ec;
                        std::string fragment = kSnippet;
                        if (!contents.empty() && contents.back() != '\n')
                            fragment.insert(0, "\n");
                        if (!WriteProfileAtomic(profile, contents + fragment, mode, issue))
                            return false;
                        state["profile"] = profile.u8string();
                        state["profile_fragment"] = fragment;
                        state["profile_created"] = !existed;
                    }
                }
                else
                {
                    state["profile"] = profile.u8string();
                    if (!state.contains("profile_fragment")) state["profile_fragment"] = kSnippet;
                }
            }
            else
            {
                extraHint = "请在当前 shell 的登录配置中将 ~/.local/bin 加入 PATH";
            }

            state["enabled"] = true;
            finalState = state;
            return true;
        }, error);

        if (!updated) return false;
        statusOut = BuildStatus(finalState, home, target, extraHint);
        return true;
    }

    void EnsureOnStartup()
    {
        nlohmann::json state;
        if (JsonStore::Read(StatePath(), state) && state.is_object() &&
            state.contains("enabled") && state["enabled"].is_boolean() &&
            !state["enabled"].get<bool>())
            return;

        const fs::path target = GetExecutablePath();
        if (!IsValidAppTarget(target)) return;

        nlohmann::json ignoredStatus;
        std::string ignoredError;
        (void)SetEnabled(true, ignoredStatus, ignoredError);
    }

    bool Remove(std::string& error)
    {
        error.clear();
        nlohmann::json state;
        if (!JsonStore::Read(StatePath(), state) || !state.is_object())
            return true;
        return RemoveOwnedEntries(state, ResolveHome(), GetExecutablePath(), error);
    }
}

void RemoveGlobalCli()
{
    std::string ignored;
    GlobalCli::Remove(ignored);
}
