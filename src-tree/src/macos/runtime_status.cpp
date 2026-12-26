#include "runtime_status.h"

#include "app_version.h"
#include "file_path.h"
#include "json_store.h"
#include "runtime_status_writer.h"
#include "status.h"

#include <nlohmann/json.hpp>

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <ctime>
#include <memory>
#include <mutex>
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

    nlohmann::json Payload()
    {
        const Status::Snapshot snapshot = Status::Get();
        nlohmann::json data = nlohmann::json::object();
        data["schema"] = 1;
        data["version"] = AppVersion::String;
        data["embedded"] = true;
        data["pid"] = static_cast<int>(getpid());
        data["state"] = StateKey(snapshot.state);
        data["state_text"] = Status::StateText(snapshot.state);
        data["detail"] = snapshot.detail;
        data["check_system_path"] = snapshot.checkSystemPath;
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
        data["retry_blocked"] = snapshot.retryBlocked;
        data["monitor_interval"] = snapshot.monitorInterval;
        data["next_check_at"] = snapshot.nextCheckTime;
        data["probe_count"] = snapshot.probeCount;
        data["power_saving"] = snapshot.powerSaving;
        data["online_since"] = snapshot.onlineSince;
        data["campus_verified_at"] = snapshot.campusVerifiedAt;
        return data;
    }

    struct StatusSignal
    {
        std::mutex mutex;
        std::condition_variable changed;
        bool pending = false;
    };
}

RuntimeStatus::Writer::Clock::time_point RuntimeStatus::Writer::Refresh(Clock::time_point now, std::time_t wallNow)
{
    constexpr auto heartbeat = std::chrono::seconds(30);
    auto data = Payload();
    // Compare only the fields the host can display. Add the timestamp after deciding to publish.
    auto payload = data.dump();
    if (payload == lastPayload_ && now < deadline_ && wallNow >= lastWall_ &&
        std::difftime(wallNow, lastWall_) < heartbeat.count())
        return deadline_;

    data["updated_at"] = static_cast<long long>(wallNow);
    std::string error;
    if (JsonStore::AtomicReplacePrivateFile(path_, data.dump(2) + "\n", error)) {
        lastPayload_ = std::move(payload);
        lastWall_ = wallNow;
        deadline_ = now + heartbeat;
        return deadline_;
    }
    return now + std::chrono::seconds(1);
}

void RuntimeStatus::StartPublisher()
{
    static std::atomic<bool> started{false};
    if (started.exchange(true)) return;

    std::thread([] {
        const fs::path configPath = GetConfigPath();
        if (configPath.empty()) return;
        Writer writer(configPath.parent_path() / "runtime-status.json");
        auto signal = std::make_shared<StatusSignal>();
        // Only embedded mode starts this publisher. Standalone mode owns the same callback for its UI.
        Status::SetChangeCallback([signal] {
            std::lock_guard<std::mutex> lock(signal->mutex);
            signal->pending = true;
            signal->changed.notify_one();
        });
        while (true)
        {
            auto next = Writer::Clock::now() + std::chrono::seconds(1);
            try
            {
                next = writer.Refresh(Writer::Clock::now(), std::time(nullptr));
            }
            catch (...)
            {
                // Keep the previous file and retry. No successful heartbeat was recorded.
            }
            std::unique_lock<std::mutex> lock(signal->mutex);
            signal->changed.wait_until(lock, next, [&] { return signal->pending; });
            signal->pending = false;
        }
    }).detach();
}
