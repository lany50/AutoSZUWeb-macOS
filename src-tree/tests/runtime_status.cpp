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

    {
        Writer evidence(root / "evidence.json");
        const char* teaching = "深大教学区 SRun";
        const char* ip = "192.0.2.10";
        auto published = [&](int second) {
            evidence.Refresh(start + std::chrono::seconds(second), wall + second);
            nlohmann::json value;
            return JsonStore::Read(root / "evidence.json", value) ?
                value.value("campus_verified_at", -1LL) : -1LL;
        };
        Status::SetNetwork(teaching, ip);
        Status::SetState(Status::State::Online);
        Status::SetMonitoring(30, true, true);
        Status::SetLatency(17);
        Check(published(0) == 0, "a default-path probe does not attest to campus connectivity");
        Status::SetCampusVerifiedAt(wall);
        Check(published(1) == wall, "verified campus time is present in the published JSON");
        Status::SetNetwork(teaching, ip);
        Status::SetState(Status::State::Online);
        Status::SetLatency(11);
        Status::SetMonitoring(60, true, true);
        Check(published(2) == wall && published(32) == wall,
            "unchanged network, default probes and idle heartbeat preserve the original verification time");
        Status::SetNetwork(teaching, "192.0.2.11");
        Check(published(33) == 0, "an IP change clears verification even with the same campus label");
        Status::SetCampusVerifiedAt(wall + 34);
        Status::SetNetwork("其他或未确认网络", "192.0.2.11");
        Check(published(35) == 0, "a different network label clears verification even with the same IP");
        Status::SetNetwork(teaching, ip);
        Status::SetCampusVerifiedAt(wall + 36);
        Status::SetCampusVerifiedAt(0);
        Check(published(37) == 0, "an online route can explicitly invalidate campus verification");
        for (bool accepted : {false, true}) {
            Status::SetState(Status::State::Online);
            Status::SetCampusVerifiedAt(wall + 38);
            Status::RecordAuth(accepted, "fixture", ip, "");
            Check(Status::Get().campusVerifiedAt == 0, "a new authentication result clears previous verification");
        }
        Status::SetState(Status::State::Online);
        Status::SetCampusVerifiedAt(wall + 39);
        Status::SetState(Status::State::Offline, "disconnected");
        Check(published(40) == 0, "leaving the online state removes verification from the heartbeat");
        Status::SetCampusVerifiedAt(wall + 41);
        Check(Status::Get().campusVerifiedAt == 0, "an offline snapshot cannot carry new campus verification");
        Status::SetState(Status::State::Online);
        Status::SetRetry("fixture-blocked", true);
        published(42);
        Check(JsonStore::Read(root / "evidence.json", saved) && saved.value("retry_blocked", false) &&
            saved.value("state", "") == "online", "an external login does not hide a suspended automatic login");
        Status::CredentialsChanged();
        published(43);
        Check(JsonStore::Read(root / "evidence.json", saved) && !saved.value("retry_blocked", true) &&
            saved.value("state", "") == "online" && saved.value("last_auth_time", "missing").empty() &&
            saved.value("last_auth_method", "missing").empty() && !saved.value("last_auth_ok", true),
            "replacing credentials preserves the current connection without reusing an old attempt");
        Status::SetState(Status::State::Offline);
    }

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
