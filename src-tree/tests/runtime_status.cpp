#include "json_store.h"
#include "runtime_status.h"
#include "runtime_status_writer.h"
#include "status.h"

#include <cstdio>
#include <cstdlib>
#include <sys/stat.h>
#include <sys/wait.h>
#include <thread>
#include <unistd.h>

using namespace std::chrono_literals;
using Writer = RuntimeStatus::Writer;
namespace fs = std::filesystem;

namespace
{
    int failures = 0;
    void Check(bool ok, const char* description)
    {
        std::printf("%s %s\n", ok ? "PASS" : "FAIL", description);
        if (!ok) ++failures;
    }
    bool HasState(const fs::path& file, const char* state)
    {
        for (int i = 0; i < 150; ++i) {
            nlohmann::json saved;
            if (JsonStore::Read(file, saved) && saved.value("state", "") == state &&
                saved.value("pid", -1) == getpid()) return true;
            std::this_thread::sleep_for(20ms);
        }
        return false;
    }
}

int main()
{
    char path[] = "/tmp/autoszu-runtime-status-XXXXXX";
    if (!mkdtemp(path)) return 2;
    const fs::path root = path, file = root / "runtime-status.json";
    constexpr std::time_t wall = 1800000000;
    const Writer::Clock::time_point start{};
    Writer writer(file);
    Status::SetState(Status::State::Online, "fixture");

    int writes = 0;
    bool deadlinesOK = true;
    struct stat previous{};
    for (int second = 0; second < 600; ++second) {
        const auto now = start + std::chrono::seconds(second);
        Status::SetState(Status::State::Online, "fixture"); // duplicate notifications
        const auto deadline = writer.Refresh(now, wall + second);
        deadlinesOK &= deadline == start + std::chrono::seconds(second - second % 30) + 30s;
        struct stat info{};
        if (stat(file.c_str(), &info) != 0) { deadlinesOK = false; break; }
        if (info.st_ino != previous.st_ino) ++writes; // file atomically replaced
        previous = info;
    }
    Check(writes == 20 && deadlinesOK, "ten idle minutes with duplicate events produce twenty writes, including startup");
    nlohmann::json saved;
    Check((previous.st_mode & 0777) == 0600 && JsonStore::Read(file, saved) &&
        saved.value("updated_at", 0LL) == wall + 570 && saved.value("pid", -1) == getpid() &&
        saved.value("schema", -1) == 1, "heartbeat preserves timestamp, permissions and process identity");

    Status::SetState(Status::State::Offline, "disconnected");
    Check(writer.Refresh(start + 599s, wall + 599) == start + 629s &&
        JsonStore::Read(file, saved) && saved.value("state", "") == "offline" &&
        saved.value("updated_at", 0LL) == wall + 599, "a changed state is published before the heartbeat");
    Check(writer.Refresh(start + 600s, wall + 1200) == start + 630s && JsonStore::Read(file, saved) &&
        saved.value("updated_at", 0LL) == wall + 1200, "first refresh after a long sleep renews the wall-clock timestamp");

    const fs::path failed = root / "blocked";
    fs::create_directory(failed);
    Writer retry(failed);
    Check(retry.Refresh(start, wall) == start + 1s, "failed write schedules retry");
    fs::remove(failed);
    Check(retry.Refresh(start + 1s, wall + 1) == start + 31s && JsonStore::Read(failed, saved),
        "failed write does not suppress recovery");

    // Use a child for the real lifetime-of-process publisher; the parent owns all test files.
    const auto child = fork();
    if (child == 0) {
        if (setenv("AUTOSZUWEB_DATA_ROOT", path, 1) != 0) _exit(2);
        const auto childFile = root / "AutoSZUWeb" / "runtime-status.json";
        RuntimeStatus::StartPublisher();
        if (!HasState(childFile, "offline")) _exit(2);
        Status::SetState(Status::State::Attention, "changed");
        _exit(HasState(childFile, "attention") ? 0 : 1);
    }
    int status = 0;
    Check(child > 0 && waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 0,
        "embedded publisher wakes on a state change without waiting for its 30-second heartbeat");
    fs::remove_all(root);
    return failures ? 1 : 0;
}
