#include "app_ui.h"
#include "app_version.h"
#include "eportal_request.h"
#include "eportal_response.h"
#include "network.h"
#include "status.h"
#include "web.h"
#include "internal/curl_cancel.h"
#include "srun.h"
#include "sys.h"

#include <curl/curl.h>
#include <nlohmann/json.hpp>
#include <cstdlib>
#include <string>

bool IsFirstBoot();

namespace
{
    size_t WriteCallback(void* contents, size_t size, size_t count, void* data)
    {
        auto& body = *static_cast<std::string*>(data);
        if (size && count > 65536 / size) return 0;
        if (body.size() + size * count > 65536) return 0;
        body.append(static_cast<char*>(contents), size * count);
        return size * count;
    }

    void ReplaceAll(std::string& text, const std::string& secret)
    {
        if (secret.empty()) return;
        size_t pos = 0;
        while ((pos = text.find(secret, pos)) != std::string::npos)
        {
            text.replace(pos, secret.size(), "[已隐藏]");
            pos += std::string("[已隐藏]").size();
        }
    }

    std::string Sanitize(std::string text, const std::string& account,
                          const std::string& password)
    {
        ReplaceAll(text, password);
        ReplaceAll(text, account);
        auto* curl = curl_easy_init();
        if (curl)
        {
            for (const auto* value : {&password, &account})
            {
                auto* encoded = curl_easy_escape(curl, value->c_str(), static_cast<int>(value->size()));
                if (encoded) { ReplaceAll(text, encoded); curl_free(encoded); }
            }
            curl_easy_cleanup(curl);
        }
        for (auto& ch : text)
            if (static_cast<unsigned char>(ch) < 0x20) ch = ' ';
        if (text.size() > 480)
        {
            size_t end = 480;
            while (end && (static_cast<unsigned char>(text[end]) & 0xc0) == 0x80) --end;
            text = text.substr(0, end) + "…";
        }
        return text;
    }

    Auth::Result LoginDormitory(const std::string& account, const std::string& password,
                                const Observation::Campus& context,
                                const Operation::Cancelled& cancelled)
    {
        Auth::Result outcome;
        outcome.method = "ePortal(宿舍区)";
        outcome.failure = Auth::Failure::Protocol;
        CURL* curl = curl_easy_init();
        if (!curl) { outcome.message = "curl 初始化失败"; return outcome; }
        const auto url = EPortal::LoginUrl(curl, account, password, context.dormUserIp,
                                          context.dormUserMac, arc4random_uniform(10000));
        if (url.empty())
        {
            curl_easy_cleanup(curl);
            outcome.message = "宿舍区请求参数编码失败";
            return outcome;
        }
        auto* resolves = Observation::ConfigureDirect(curl, context.env);
        std::string body;
        curl_easy_setopt(curl, CURLOPT_URL, url.c_str());
        curl_easy_setopt(curl, CURLOPT_REFERER, "http://172.30.255.42/");
        curl_easy_setopt(curl, CURLOPT_USERAGENT, (std::string("AutoSZUWeb/") + AppVersion::String).c_str());
        curl_easy_setopt(curl, CURLOPT_WRITEFUNCTION, WriteCallback);
        curl_easy_setopt(curl, CURLOPT_WRITEDATA, &body);
        curl_easy_setopt(curl, CURLOPT_CONNECTTIMEOUT, 3L);
        curl_easy_setopt(curl, CURLOPT_TIMEOUT, 6L);
        curl_easy_setopt(curl, CURLOPT_NOSIGNAL, 1L);
        curl_easy_setopt(curl, CURLOPT_FOLLOWLOCATION, 0L);
        Operation::ConfigureCancellation(curl, cancelled);
        const auto code = Operation::Perform(curl, cancelled);
        long status = 0;
        curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &status);
        if (code == CURLE_ABORTED_BY_CALLBACK || Operation::IsCancelled(cancelled))
        {
            outcome.failure = Auth::Failure::Cancelled;
            outcome.message = Auth::FailureName(outcome.failure);
        }
        else if (EPortal::ServiceUnavailable(status))
        {
            outcome.failure = Auth::Failure::Server;
            outcome.message = "认证服务 HTTP " + std::to_string(status);
        }
        else if (code != CURLE_OK)
        {
            outcome.failure = Auth::Failure::Transport;
            outcome.message = "宿舍区请求失败：" + std::string(curl_easy_strerror(code));
        }
        else if (status != 200)
            outcome.message = "认证接口返回 HTTP " + std::to_string(status);
        else
            EPortal::ReadOutcome(EPortal::LoginResponse(body), outcome);
        curl_easy_cleanup(curl);
        curl_slist_free_all(resolves);
        return outcome;
    }
}

Auth::Result Authenticate(const std::string& account, const std::string& password,
                          const Observation::Campus& context,
                          const Operation::Cancelled& cancelled, bool manual)
{
    Auth::Result result;
    if (Operation::IsCancelled(cancelled))
    {
        result.failure = Auth::Failure::Cancelled;
        result.message = Auth::FailureName(result.failure);
        return result;
    }
    if (!Observation::EnsureCurl())
    {
        result.failure = Auth::Failure::Protocol;
        result.message = "网络库初始化失败";
        return result;
    }
    const auto current = Observation::ReadEnvironment();
    if (!context.Confirmed() || current.Key() != context.env.Key() || current.localIp.empty())
    {
        result.failure = Auth::Failure::NotCampus;
        result.message = "未确认当前校园网环境，未提交账号密码";
        return result;
    }
    // Refresh evidence immediately before sending credentials, even after a cached observation.
    const Operation::Cancelled stale = [&] {
        return Operation::IsCancelled(cancelled) ||
            Observation::ReadEnvironment().Key() != current.Key();
    };
    auto checked = Observation::DetectCampus(current, stale);
    if (stale())
    {
        result.failure = Auth::Failure::Cancelled;
        result.message = Auth::FailureName(result.failure);
        return result;
    }
    if (!checked.Confirmed())
    {
        result.failure = Auth::Failure::NotCampus;
        result.message = checked.evidence;
        return result;
    }
    if (checked.portal != context.portal)
    {
        result.failure = Auth::Failure::SessionChanged;
        result.message = Auth::FailureName(result.failure);
        return result;
    }
    const bool dorm = checked.portal == Observation::Portal::Dormitory;
    if (!dorm)
    {
        if (checked.acId.empty() && !context.acId.empty()) checked.acId = context.acId;
        if (checked.redirectUrl.empty() && !context.redirectUrl.empty()) checked.redirectUrl = context.redirectUrl;
    }
    if (!manual && checked.session == Observation::Session::Online)
    {
        result.alreadyOnline = true;
        result.message = "门户会话已经在线，正在复查外网";
        return result;
    }
    if (dorm || (!manual && checked.session == Observation::Session::Unknown) ||
        (manual && checked.session == Observation::Session::Online))
    {
        // A manual click can be an attempt to repair a broken data path. A timeout
        // on that path cannot authorize another password submission to an online session.
        const auto direct = Observation::CheckInternet(&current, 3000, false, &checked, stale);
        if (stale() || direct.cancelled)
        {
            result.failure = Auth::Failure::Cancelled;
            result.message = Auth::FailureName(result.failure);
            return result;
        }
        if (direct.state == Observation::Internet::Online)
        {
            result.alreadyOnline = true;
            result.message = "物理网络已可上网，正在复查默认出口";
            return result;
        }
        if (dorm && EPortal::ServiceUnavailable(checked.dormServiceStatus))
        {
            result.method = "ePortal(宿舍区)";
            result.failure = Auth::Failure::Server;
            result.message = "宿舍区认证服务 HTTP " + std::to_string(checked.dormServiceStatus) +
                "，未提交账号密码";
            return result;
        }
        if (checked.session != Observation::Session::Offline &&
            (direct.state != Observation::Internet::Captive || !direct.campusIntercept))
        {
            if (checked.session == Observation::Session::Online)
            {
                result.alreadyOnline = true;
                result.message = "门户报告已有会话，物理直连未通过；未重复提交密码";
                return result;
            }
            result.failure = Auth::Failure::SessionChanged;
            result.message = Auth::FailureName(result.failure);
            return result;
        }
        if (checked.portal == Observation::Portal::Teaching)
        {
            if (!direct.acId.empty()) checked.acId = direct.acId;
            if (!direct.redirectUrl.empty()) checked.redirectUrl = direct.redirectUrl;
        }
    }
    if (dorm)
    {
        if (!EPortal::ValidUserIp(checked.dormUserIp) ||
            (!checked.dormUserMac.empty() && !EPortal::ValidUserMac(checked.dormUserMac)))
        {
            result.failure = Auth::Failure::SessionChanged;
            result.message = "宿舍门户未提供有效的校园网地址，未提交账号密码，请稍后重新检查";
            return result;
        }
        result = LoginDormitory(account, password, checked, stale);
    }
    else
    {
        result.method = "SRun(教学区)";
        result.ok = SrunLogin(account, password, result.message, result.failure, checked, stale);
    }
    if (stale() || result.failure == Auth::Failure::Cancelled)
    {
        result.ok = false;
        result.failure = Auth::Failure::Cancelled;
        result.message = Auth::FailureName(result.failure);
        return result;
    }
    result.message = Sanitize(result.message, account, password);
    const auto detail = result.ok ? result.message
        : std::string(Auth::FailureName(result.failure)) + "；" + result.message;
    WriteAuthLog(result.method, result.ok, current.localIp, detail);
    Status::RecordAuth(result.ok, result.method, current.localIp, result.ok ? "" : detail);
    if (IsFirstBoot() && AppUI::ShouldShowAuthenticationResult())
        AppUI::ShowMessage(detail, "认证结果");
    return result;
}

bool Login(const std::string& account, const std::string& password, std::string& message)
{
    const auto result = Authenticate(account, password,
        Observation::DetectCampus(Observation::ReadEnvironment()));
    message = result.message;
    return result.ok;
}

bool Login(const std::string& account, const std::string& password)
{
    std::string message;
    return Login(account, password, message);
}
