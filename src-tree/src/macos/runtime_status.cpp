#include "runtime_status.h"

#include "app_version.h"
#include "file_path.h"
#include "json_store.h"
#include "status.h"

#include <nlohmann/json.hpp>

#include <atomic>
#include <chrono>
#include <cstdio>
#include <ctime>
#include <string>
#include <thread>
#include <unistd.h>

namespace
{
    const char* StateKey(Status::State state)
    {
        switch (state)
        {
            case Status::State::Online:         return "online";
            case Status::State::Offline:        return "offline";
            case Status::State::Authenticating: return "authenticating";
            case Status::State::Paused:         return "paused";
            case Status::State::Waiting:        return "waiting";
            case Status::State::Attention:      return "attention";
            case Status::State::Unknown:        break;
        }
        return "unknown";
    }

    std::string Serialize()
    {
        const Status::Snapshot snapshot = Status::Get();
        nlohmann::json data = nlohmann::json::object();
        data["schema"] = 1;
        data["version"] = AppVersion::String;
        data["embedded"] = true;
        data["pid"] = static_cast<int>(getpid());
        data["updated_at"] = static_cast<long long>(std::time(nullptr));
        data["state"] = StateKey(snapshot.state);
        data["state_text"] = Status::StateText(snapshot.state);
        data["detail"] = snapshot.detail;
        data["network_label"] = snapshot.networkLabel;
        data["ip"] = snapshot.currentIp;
        data["latency_ms"] = snapshot.latencyMs;
        data["last_auth_time"] = snapshot.lastAuthTime;
        data["last_auth_method"] = snapshot.lastAuthMethod;
        data["last_auth_ip"] = snapshot.lastAuthIp;
        data["last_auth_ok"] = snapshot.lastAuthOk;
        data["auth_count"] = snapshot.authCount;
        data["auth_in_progress"] = snapshot.authInProgress;
        data["manual_auth_pending"] = snapshot.manualAuthPending;
        data["auto_auth"] = snapshot.autoAuth;
        data["retry_text"] = snapshot.retryText;
        data["monitor_interval"] = snapshot.monitorInterval;
        data["next_check_at"] = snapshot.nextCheckTime;
        data["probe_count"] = snapshot.probeCount;
        data["power_saving"] = snapshot.powerSaving;
        data["online_since"] = snapshot.onlineSince;
        return data.dump(2) + "\n";
    }
}

void RuntimeStatus::StartPublisher()
{
    static std::atomic<bool> started{false};
    if (started.exchange(true)) return;

    std::thread([] {
        const fs::path configPath = GetConfigPath();
        if (configPath.empty()) return;
        const fs::path path = configPath.parent_path() / "runtime-status.json";
        std::string last;
        while (true)
        {
            std::string bytes;
            try
            {
                bytes = Serialize();
            }
            catch (...)
            {
                bytes.clear();
            }
            if (!bytes.empty() && bytes != last)
            {
                std::string error;
                if (JsonStore::AtomicReplacePrivateFile(path, bytes, error)) last = bytes;
            }
            std::this_thread::sleep_for(std::chrono::seconds(1));
        }
    }).detach();
}
