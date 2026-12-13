#include "verified_auth.h"
#include "auth_attempt.h"
#include "event_history.h"
#include "file_path.h"
#include "json_store.h"
#include "proxy_auth.h"
#include "status.h"
#include "web.h"
#include "eportal_request.h"

#ifdef __APPLE__
#include "notify.h"
#include "proxy_pause.h"
#include "proxy_tunnel.h"
#include <CommonCrypto/CommonDigest.h>
#else
#include <openssl/sha.h>
#endif

#include <chrono>
#include <thread>

namespace Auth
{
    std::string SavedCredentialKey(const std::string& encryptedAccount, const std::string& encryptedPassword)
    {
        if (encryptedAccount.empty() || encryptedPassword.empty()) return {};
        const auto bytes = std::to_string(encryptedAccount.size()) + ":" + encryptedAccount + encryptedPassword;
        unsigned char digest[32];
#ifdef __APPLE__
        CC_SHA256(bytes.data(), static_cast<CC_LONG>(bytes.size()), digest);
#else
        SHA256(reinterpret_cast<const unsigned char*>(bytes.data()), bytes.size(), digest);
#endif
        constexpr char hex[] = "0123456789abcdef";
        std::string key;
        key.reserve(64);
        for (const auto byte : digest)
        {
            key += hex[byte >> 4];
            key += hex[byte & 15];
        }
        return key;
    }

    static long long NowMicros()
    {
        return std::chrono::duration_cast<std::chrono::microseconds>(
            std::chrono::system_clock::now().time_since_epoch()).count();
    }

    static fs::path DormitoryGuardPath()
    {
        const auto root = GetConfigPath().parent_path();
        return root.empty() ? fs::path{} : root / "dormitory-auth.json";
    }

    DormitoryGuard ReadDormitoryGuard(const std::string& key)
    {
        nlohmann::json data;
        if (key.empty() || !JsonStore::Read(DormitoryGuardPath(), data) || !data.is_object() ||
            data["key"] != key || !data["at"].is_number_integer()) return {};
        const auto at = data["at"].get<long long>();
        if (at <= 0) return {};
        DormitoryGuard guard;
        if (data["result"] == "credentials") guard.failure = Failure::Credentials;
        else if (data["result"] == "restricted") guard.failure = Failure::AccountRestricted;
        else if (data["result"] == "accepted")
        {
            guard.accepted = true;
            const auto age = NowMicros() - at;
            if (age >= 0 && age < 60'000'000)
                guard.retryAfter = 60 - static_cast<int>(age / 1'000'000);
        }
        else if (data["result"] == "server")
        {
            const auto age = NowMicros() - at;
            if (age < 0 || age >= 120'000'000) return {};
            guard.failure = Failure::Server;
            guard.retryAfter = 120 - static_cast<int>(age / 1'000'000);
        }
        else return {};
        guard.revision = std::to_string(at);
        return guard;
    }

    // Called only inside the authentication lock. Store no response or user
    // identifiers. An existing session cannot prove the saved password worked.
    static void RecordDormitoryResult(const std::string& key, const Result& result)
    {
        if (key.size() != 64 || key.find_first_not_of("0123456789abcdef") != std::string::npos ||
            result.alreadyOnline) return;
        const char* outcome;
        if (result.ok && result.failure == Failure::None) outcome = "accepted";
        else if (result.failure == Failure::Credentials) outcome = "credentials";
        else if (result.failure == Failure::AccountRestricted) outcome = "restricted";
        else if (result.failure == Failure::Server)
        {
            const auto prior = ReadDormitoryGuard(key).failure;
            if (prior == Failure::Credentials || prior == Failure::AccountRestricted) return;
            outcome = "server";
        }
        else return;
        const nlohmann::json receipt{{"key", key}, {"at", NowMicros()}, {"result", outcome}};
        std::string error;
        if (!JsonStore::AtomicReplacePrivateFile(DormitoryGuardPath(), receipt.dump(), error))
            History::Record("auth-guard", "宿舍认证结果未能同步", "请检查本机数据目录的写入权限");
    }

    Observation::InternetResult Probe(const Operation::Cancelled& cancelled, const Observation::Environment& env)
    {
        Status::SetMonitoring(0, Status::Get().powerSaving, true);
        Observation::Campus network;
        network.env = env;
        const auto result = Observation::CheckInternet(nullptr, 3000, false, &network, cancelled);
        if (!result.cancelled && !(cancelled && cancelled())) Status::SetLatency(result.latencyMs);
        return result;
    }

    bool Route::Interrupted() const
    {
        return control != WakeSignal::ControlGeneration() || (settingsChanged && settingsChanged());
    }
    bool Route::Cancelled() const { return generation != WakeSignal::Generation() || Interrupted(); }
    bool Route::Stale() const { return Cancelled() || env.Key() != Observation::ReadEnvironment().Key(); }

#ifdef __APPLE__
    bool Route::AwaitRoute(const Observation::Environment& original, bool tunnel)
    {
        using namespace std::chrono_literals;
        const auto deadline = std::chrono::steady_clock::now() + 4s;
        auto since = std::chrono::steady_clock::now();
        uint64_t seen = WakeSignal::Generation();
        std::string key;
        while (std::chrono::steady_clock::now() < deadline && !Interrupted())
        {
            const auto next = Observation::ReadEnvironment();
            if (!Observation::SamePhysicalNetwork(original, next)) return false;
            const auto stamp = WakeSignal::Generation();
            const bool expected = tunnel ? next.tunnelDefault : next.defaultInterface == next.interfaceName;
            if (!expected || stamp != seen || next.Key() != key)
            {
                since = std::chrono::steady_clock::now();
                seen = stamp;
                key = next.Key();
            }
            else if (std::chrono::steady_clock::now() - since >= 300ms)
            {
                env = next;
                generation = stamp;
                return !Stale();
            }
            std::this_thread::sleep_for(100ms);
        }
        return false;
    }
#endif

    static Result Failed(Auth::Failure kind)
    {
        Auth::Result result;
        result.failure = kind;
        result.message = Auth::FailureName(kind);
        return result;
    }

    // The resident may have completed its observations just before a separate
    // --saved operation finished. Recheck under the same cross-process lock,
    // including portals first identified while the tunnel is paused.
    static bool DeferDormitory(Verified& result, const Route& route, const Observation::Campus& campus, bool manual)
    {
        if (manual || campus.portal != Observation::Portal::Dormitory) return false;
        const auto guard = ReadDormitoryGuard(route.savedCredentialKey);
        if (guard.failure == Failure::None && guard.retryAfter == 0) return false;
        result.dormitoryDeferred = true;
        result.auth = Failed(guard.accepted ? Failure::Busy : guard.failure);
        return true;
    }

#ifdef __APPLE__
    static void AuthenticateOnPhysicalRoute(Verified& result, const Route& route,
        const std::string& account, const std::string& password, bool manual,
        Observation::Campus& context, Observation::CampusHint& hint)
    {
        const Operation::Cancelled cancelled = [&] { return route.Stale(); };
        const auto campus = Observation::DetectCampus(route.env, cancelled);
        Observation::InternetResult direct;
        if (campus.Confirmed() && !cancelled())
        {
            hint.Remember(campus);
            direct = Observation::CheckInternet(&route.env, 3000, false, &campus, cancelled);
        }
        if (cancelled() || direct.cancelled)
        {
            result.auth = Failed(Auth::Failure::Cancelled);
            return;
        }
        switch (ProxyAuth::AfterPause(manual, context.portal, campus, direct))
        {
            case ProxyAuth::DirectAction::Login:
                context = campus;
                if (DeferDormitory(result, route, campus, manual)) break;
                Status::SetRetry("Quantumult X 已暂停，正在直连认证");
                result.sessionUncertain = false;
                result.auth = Authenticate(account, password, campus, cancelled, manual);
                if (campus.portal == Observation::Portal::Dormitory && !cancelled())
                    RecordDormitoryResult(route.savedCredentialKey, result.auth);
                break;
            case ProxyAuth::DirectAction::Online:
                context = campus;
                result.sessionUncertain = false;
                // A read-only "online" label cannot clear a real portal rejection
                // (e.g. E2901) while even the non-tunnel physical probe still fails.
                if (direct.state != Observation::Internet::Online &&
                    (result.auth.failure == Failure::Server || result.auth.failure == Failure::Rejected ||
                     result.auth.failure == Failure::Protocol || result.auth.failure == Failure::UnknownAcType))
                    break;
                result.auth = {};
                result.auth.alreadyOnline = true;
                result.auth.message = direct.state == Observation::Internet::Online
                    ? "物理直连已通过外网检查" : "门户报告已有会话，物理直连未通过";
                break;
            case ProxyAuth::DirectAction::NoPortal:
                // No fresh evidence permits a login. Preserve any concrete rejection from the first try.
                result.sessionUncertain = false;
                break;
            case ProxyAuth::DirectAction::ChangedPortal:
                result.auth = Failed(Failure::SessionChanged);
                break;
            case ProxyAuth::DirectAction::Uncertain:
                result.sessionUncertain = result.auth.failure == Failure::NotCampus;
                break;
        }
    }

    static void RetryWithoutTunnel(Verified& result, Route& route, const std::string& account,
        const std::string& password, bool manual, Observation::Campus& context, Observation::CampusHint& hint)
    {
        const auto original = route.env;
        const Operation::Cancelled switchingCancelled = [&] {
            return route.Interrupted() || !Observation::SamePhysicalNetwork(original, Observation::ReadEnvironment());
        };
        if (route.Stale() || !ProxyTunnel::Connected()) return;
        ProxyPause::Session session;
        Status::SetRetry("正在暂时关闭 Quantumult X，准备直连校园门户");
        const auto paused = session.Pause(switchingCancelled);
        result.pauseAttempted = paused != ProxyPause::BeginResult::NoTunnel;
        if (paused == ProxyPause::BeginResult::Paused)
        {
            History::Record("proxy-pause", "已暂时关闭 Quantumult X", "正在通过物理网络重新确认校园门户");
            if (route.AwaitRoute(original, false))
                AuthenticateOnPhysicalRoute(result, route, account, password, manual, context, hint);
            else
                result.auth = Failed(Auth::Failure::Cancelled);
        }
        else if (paused == ProxyPause::BeginResult::Cancelled)
            result.auth = Failed(Auth::Failure::Cancelled);
        else if (paused == ProxyPause::BeginResult::Failed)
            History::Record("proxy-pause-failed", "未能暂停 Quantumult X", "已结束本轮直连重试");

        if (paused == ProxyPause::BeginResult::Paused) Status::SetRetry("正在恢复原来的 Quantumult X 连接");
        const auto restored = session.Restore();
        if (restored == ProxyPause::RestoreResult::Failed)
        {
            result.restoreFailed = true;
            History::Record("proxy-restore-failed", "Quantumult X 恢复未确认", "请在 Quantumult X 中检查原连接");
            Notify::Post("请检查 Quantumult X", "校园网认证流程已结束，原代理连接未能确认恢复", true);
        }
        else if (restored == ProxyPause::RestoreResult::Restored)
        {
            History::Record("proxy-restored", "原 Quantumult X 连接已恢复", "系统已确认原隧道连接");
            if (!route.AwaitRoute(original, true)) result.auth = Failed(Auth::Failure::Cancelled);
        }
    }
#endif

    static void VerifyInternet(Verified& result, const Route& route, const Observation::Campus& context,
                               const Operation::Cancelled& cancelled)
    {
        result.current = Probe(cancelled, route.env);
        result.direct = {};
        const bool defaultOnline = result.current.state == Observation::Internet::Online;
        const bool dormitory = context.portal == Observation::Portal::Dormitory;
        result.dormitoryVerificationPending = false;
        if ((!defaultOnline || dormitory) && !cancelled())
            result.direct = Observation::CheckInternet(&route.env, 3000, false, &context, cancelled);
        if (dormitory && defaultOnline && result.direct.state != Observation::Internet::Online && !cancelled())
        {
            const auto fresh = Observation::DetectCampus(route.env, cancelled);
            result.dormitoryVerificationPending = fresh.portal != Observation::Portal::Dormitory ||
                fresh.session != Observation::Session::Online;
        }
    }

    Verified RunVerifiedAuth(const std::string& account, const std::string& password,
        const Observation::Campus& initialCampus, bool manual, Route& route, Observation::CampusHint& hint,
        bool allowPause, bool investigate)
    {
        Verified result;
        auto context = initialCampus;
        result.portal = context.portal;
        Auth::Attempt attempt(GetConfigPath().parent_path());
        if (!attempt.Acquired())
        {
            result.auth.failure = Auth::Failure::Busy;
            result.auth.message = Auth::FailureName(result.auth.failure);
            return result;
        }
        const Operation::Cancelled cancelled = [&] { return route.Stale(); };
        if (cancelled())
        {
            result.auth = Failed(Failure::Cancelled);
            return result;
        }
        if (DeferDormitory(result, route, context, manual)) return result;
        Status::SetState(Status::State::Authenticating, "正在重新确认校园门户…");
        Status::SetRetry(manual ? "手动认证中" : "自动认证中");
        History::Record("auth-start", manual ? "手动认证已开始" : "自动认证已开始", "正在重新确认当前深大门户");
        if (investigate)
        {
            result.auth = Failed(Auth::Failure::NotCampus);
            result.sessionUncertain = context.Confirmed();
        }
        else
        {
            result.auth = Authenticate(account, password, context, cancelled, manual);
            if (context.portal == Observation::Portal::Dormitory && !cancelled())
                RecordDormitoryResult(route.savedCredentialKey, result.auth);
        }
        if ((result.auth.ok || result.auth.alreadyOnline) && !cancelled())
            VerifyInternet(result, route, context, cancelled);
#ifdef __APPLE__
        const bool acceptedButOffline = result.auth.ok &&
            result.current.state != Observation::Internet::Online && result.direct.state != Observation::Internet::Online;
        // The dorm request is already bound to the physical interface. Neither
        // a server reply nor a pending activation warrants resending credentials.
        const bool dormReply = context.portal == Observation::Portal::Dormitory &&
            result.auth.failure != Failure::Transport && result.auth.failure != Failure::NotCampus;
        const bool unavailable = context.portal != Observation::Portal::Teaching &&
            EPortal::ServiceUnavailable(context.dormServiceStatus);
        if (allowPause && !dormReply && !unavailable &&
            (ProxyAuth::Retryable(result.auth.failure) || acceptedButOffline) && !cancelled())
        {
            // After an accepted request, require fresh evidence of an unauthenticated session
            // before sending a second login, even when the first request was manual.
            RetryWithoutTunnel(result, route, account, password, manual && !acceptedButOffline, context, hint);
            result.portal = context.portal;
            if (result.pauseAttempted && (result.auth.ok || result.auth.alreadyOnline) &&
                !result.restoreFailed && !cancelled())
                VerifyInternet(result, route, context, cancelled);
        }
#endif
        if (result.auth.failure == Failure::SessionChanged) result.sessionUncertain = true;
        return result;
    }
}
