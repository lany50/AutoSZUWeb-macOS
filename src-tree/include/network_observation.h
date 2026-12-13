#pragma once

#include <curl/curl.h>
#include "operation.h"
#include <algorithm>
#include <cctype>
#include <string>
#include <string_view>
#include <vector>

namespace Observation
{
    struct Environment
    {
        std::string interfaceName;
        std::string localIp;
        std::string router;
        std::string defaultInterface;
        std::vector<std::string> dnsServers;
        bool tunnelDefault = false;
        bool systemProxyKnown = false;
        bool systemProxyConfigured = false;
        // Opaque hash published for the physical IPv4 service by macOS.
        std::string physicalNetworkSignature;
        bool linkLocalOnly = false;
        std::string Key() const
        {
            std::string key = interfaceName + "/" + localIp + "/" + router + "/" +
                defaultInterface + "/" + physicalNetworkSignature + (linkLocalOnly ? "/ll" : "");
            for (const auto& dns : dnsServers) key += "/" + dns;
            return key;
        }
    };
    inline bool SamePhysicalNetwork(const Environment& a, const Environment& b)
    {
        if (a.interfaceName.empty() || a.localIp.empty() || a.router.empty() ||
            a.interfaceName != b.interfaceName || a.localIp != b.localIp || a.router != b.router)
            return false;
        if (!a.physicalNetworkSignature.empty() || !b.physicalNetworkSignature.empty())
            return a.physicalNetworkSignature == b.physicalNetworkSignature;
        return !a.dnsServers.empty() && a.dnsServers == b.dnsServers;
    }
    Environment ReadEnvironment();

    struct DnsResult
    {
        std::string ip;
        std::string error;
        bool Ok() const { return !ip.empty(); }
    };
    DnsResult ResolveDirect(const Environment& env, const std::string& host,
                            int timeoutMs = 900, const Operation::Cancelled& cancelled = {});

    struct HttpResult
    {
        CURLcode error = CURLE_FAILED_INIT;
        long status = 0;
        std::string body;
        std::string location;
        int elapsedMs = -1;
        bool Ok() const { return error == CURLE_OK; }
    };
    // No account/cookie/header secrets. Redirects disabled, body bounded to 64 KiB.
    HttpResult Get(const std::string& url, const Environment* direct = nullptr,
                   const std::string& host = {}, const std::string& ip = {},
                   int timeoutMs = 2500, const Operation::Cancelled& cancelled = {});
    // Bind only this process's request; never alter routes or proxy settings.
    curl_slist* ConfigureDirect(CURL* curl, const Environment& env,
                               const std::string& host = {},
                               const std::string& ip = {});
    bool EnsureCurl();

    enum class Portal { None, Dormitory, Teaching };
    enum class Session { Unknown, Online, Offline };
    struct Campus
    {
        Portal portal = Portal::None;
        Session session = Session::Unknown;
        Environment env;
        std::string serverIp;
        std::string acId;
        std::string redirectUrl;
        std::string evidence;
        // Current physical portal's view of this terminal, never logged or cached on disk.
        // A dorm router can give the Mac a different address from the one seen by Dr.COM.
        std::string dormUserIp, dormUserMac;
        long dormServiceStatus = 0;
        bool Confirmed() const { return portal != Portal::None; }
    };
    // A private IP alone is never enough to authorize authentication.
    Campus DetectCampus(const Environment& env, const Operation::Cancelled& cancelled = {});
    bool IsDormitoryConfig(const std::string& body);
    bool IsTeachingResponse(const std::string& body);
    const char* PortalName(Portal portal);

    namespace Detail
    {
        inline std::string Lower(std::string_view text)
        {
            std::string out(text.size(), '\0');
            std::transform(text.begin(), text.end(), out.begin(),
                [](unsigned char ch) { return static_cast<char>(std::tolower(ch)); });
            return out;
        }
        inline bool IsKeyBoundary(std::string_view lower, size_t pos)
        {
            if (pos == 0) return true;
            const auto prev = static_cast<unsigned char>(lower[pos - 1]);
            if (!std::isalnum(prev) && prev != '_' && prev != '-') return true;
            // Percent-encoded URL delimiters (%3f='?', %26='&', %2f='/', %3b=';', %20=' ', %22='"', %27='\'')
            return pos >= 3 && lower[pos - 3] == '%' &&
                std::isxdigit(static_cast<unsigned char>(lower[pos - 2])) &&
                std::isxdigit(static_cast<unsigned char>(lower[pos - 1]));
        }
        inline std::string ReadAcDigits(std::string_view text, size_t start, size_t& endOut)
        {
            size_t pos = start;
            bool nonZero = false;
            while (pos < text.size() && std::isdigit(static_cast<unsigned char>(text[pos])))
            {
                if (text[pos] != '0') nonZero = true;
                ++pos;
            }
            const size_t len = pos - start;
            endOut = pos;
            if (!nonZero || len == 0 || len > 6) return {};
            if (pos < text.size())
            {
                const auto next = static_cast<unsigned char>(text[pos]);
                if (std::isalnum(next) || next == '_') return {};
            }
            return std::string(text.substr(start, len));
        }
        inline std::string_view TrimView(std::string_view text)
        {
            constexpr std::string_view ws = " \t\r\n";
            const auto first = text.find_first_not_of(ws);
            if (first == std::string_view::npos) return {};
            return text.substr(first, text.find_last_not_of(ws) - first + 1);
        }
    }

    inline std::string ExtractAcId(std::string_view text)
    {
        if (text.empty()) return {};
        if (text.size() > 65536) text = text.substr(0, 65536);
        const std::string lower = Detail::Lower(text);

        // 1. Explicit URL parameter ac_id=<digits> or percent-encoded ac_id%3d<digits>
        for (std::string_view key : {std::string_view("ac_id"), std::string_view("acid")})
        {
            size_t pos = 0;
            while ((pos = lower.find(key, pos)) != std::string::npos)
            {
                const size_t after = pos + key.size();
                if (Detail::IsKeyBoundary(lower, pos) && after < lower.size())
                {
                    size_t valPos = std::string::npos;
                    if (lower[after] == '=') valPos = after + 1;
                    else if (after + 3 <= lower.size() && lower.compare(after, 3, "%3d") == 0)
                        valPos = after + 3;
                    if (valPos != std::string::npos)
                    {
                        size_t end = 0;
                        auto digits = Detail::ReadAcDigits(text, valPos, end);
                        if (!digits.empty()) return digits;
                    }
                }
                pos = after;
            }
        }

        // 2. SRun NAS redirect template path /index_<digits>.html
        {
            size_t pos = 0;
            while ((pos = lower.find("index_", pos)) != std::string::npos)
            {
                const size_t valPos = pos + 6;
                if (Detail::IsKeyBoundary(lower, pos) && valPos < lower.size())
                {
                    size_t end = valPos;
                    bool nonZero = false;
                    while (end < text.size() && std::isdigit(static_cast<unsigned char>(text[end])))
                    {
                        if (text[end] != '0') nonZero = true;
                        ++end;
                    }
                    const size_t len = end - valPos;
                    if (nonZero && len >= 1 && len <= 6 && end + 4 <= lower.size() &&
                        lower.compare(end, 4, ".htm") == 0)
                        return std::string(text.substr(valPos, len));
                }
                pos = valPos;
            }
        }

        // 3. JS / JSON assignment ("ac_id": "12", var ac_id = 12, {"acid": 15})
        for (std::string_view key : {std::string_view("ac_id"), std::string_view("acid")})
        {
            size_t pos = 0;
            while ((pos = lower.find(key, pos)) != std::string::npos)
            {
                size_t cur = pos + key.size();
                if (Detail::IsKeyBoundary(lower, pos))
                {
                    if (cur < lower.size() && (lower[cur] == '"' || lower[cur] == '\'')) ++cur;
                    while (cur < lower.size() && (lower[cur] == ' ' || lower[cur] == '\t')) ++cur;
                    if (cur < lower.size() && (lower[cur] == ':' ||
                        (lower[cur] == '=' && (cur + 1 >= lower.size() || lower[cur + 1] != '='))))
                    {
                        ++cur;
                        while (cur < lower.size() && (lower[cur] == ' ' || lower[cur] == '\t')) ++cur;
                        if (cur < lower.size() && (lower[cur] == '"' || lower[cur] == '\'')) ++cur;
                        size_t end = 0;
                        auto digits = Detail::ReadAcDigits(text, cur, end);
                        if (!digits.empty()) return digits;
                    }
                }
                pos += key.size();
            }
        }
        return {};
    }

    inline std::string ExtractSoftRedirectTarget(std::string_view html)
    {
        if (html.empty() || html.size() > 16384) return {};
        const std::string lower = Detail::Lower(html);

        if (lower.find("http-equiv") != std::string::npos && lower.find("refresh") != std::string::npos)
        {
            size_t pos = lower.find("url=");
            if (pos != std::string::npos)
            {
                pos += 4;
                while (pos < html.size() && (html[pos] == ' ' || html[pos] == '\t')) ++pos;
                char quote = 0;
                if (pos < html.size() && (html[pos] == '\'' || html[pos] == '"')) quote = html[pos++];
                size_t end = pos;
                while (end < html.size())
                {
                    const char ch = html[end];
                    if (quote ? ch == quote : (ch == '"' || ch == '\'' || ch == ';' || ch == '>' ||
                        ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n')) break;
                    ++end;
                }
                const auto candidate = Detail::TrimView(html.substr(pos, end - pos));
                if (!candidate.empty()) return std::string(candidate);
            }
        }

        size_t pos = 0;
        while ((pos = lower.find("location", pos)) != std::string::npos)
        {
            const bool boundary = pos == 0 || (!std::isalnum(static_cast<unsigned char>(lower[pos - 1])) &&
                lower[pos - 1] != '_');
            size_t cur = pos + 8;
            if (boundary)
            {
                bool methodCall = false;
                if (lower.compare(cur, 5, ".href") == 0) cur += 5;
                else if (lower.compare(cur, 8, ".replace") == 0) { cur += 8; methodCall = true; }
                else if (lower.compare(cur, 7, ".assign") == 0) { cur += 7; methodCall = true; }
                while (cur < html.size() && (html[cur] == ' ' || html[cur] == '\t')) ++cur;
                if (methodCall && cur < html.size() && html[cur] == '(')
                {
                    ++cur;
                    while (cur < html.size() && (html[cur] == ' ' || html[cur] == '\t')) ++cur;
                    if (cur < html.size() && (html[cur] == '\'' || html[cur] == '"'))
                    {
                        const char quote = html[cur++];
                        const size_t end = html.find(quote, cur);
                        if (end != std::string_view::npos)
                        {
                            const auto candidate = Detail::TrimView(html.substr(cur, end - cur));
                            if (!candidate.empty()) return std::string(candidate);
                        }
                    }
                }
                else if (!methodCall && cur < html.size() && html[cur] == '=' &&
                         (cur + 1 >= html.size() || html[cur + 1] != '='))
                {
                    ++cur;
                    while (cur < html.size() && (html[cur] == ' ' || html[cur] == '\t')) ++cur;
                    if (cur < html.size() && (html[cur] == '\'' || html[cur] == '"'))
                    {
                        const char quote = html[cur++];
                        const size_t end = html.find(quote, cur);
                        if (end != std::string_view::npos)
                        {
                            const auto candidate = Detail::TrimView(html.substr(cur, end - cur));
                            if (!candidate.empty()) return std::string(candidate);
                        }
                    }
                }
            }
            pos += 8;
        }
        return {};
    }

    inline std::string ExtractCaptiveRedirectUrl(const HttpResult& http)
    {
        if (!http.Ok()) return {};
        if (http.status == 511 || (http.status >= 300 && http.status < 400))
            return std::string(Detail::TrimView(http.location));
        if (http.status == 200)
        {
            auto target = ExtractSoftRedirectTarget(http.body);
            const auto lower = Detail::Lower(target);
            if (lower.rfind("http://", 0) == 0 || lower.rfind("https://", 0) == 0)
                return target;
        }
        return {};
    }

    enum class Internet { Online, Captive, Unknown };
    struct InternetResult
    {
        Internet state = Internet::Unknown;
        int latencyMs = -1;
        int dnsFailures = 0;
        int elapsedMs = 0;
        bool campusIntercept = false;
        bool cancelled = false;
        std::string acId;
        std::string redirectUrl;
        std::string summary;
    };
    InternetResult CheckInternet(const Environment* direct = nullptr, int timeoutMs = 3000,
        bool collectAll = false, const Campus* campus = nullptr,
        const Operation::Cancelled& cancelled = {});
    const char* InternetName(Internet state);
    std::string Diagnose();
    std::string DiagnoseJson(const char* (*wifiReadiness)(const Campus&) = nullptr);
#ifdef AUTOSZUWEB_NETWORK_TESTING
    namespace Testing
    {
        void SetProbeUrls(const std::vector<std::string>& urls);
        void AdvanceProbeClock(int seconds);
        void ResetProbeCache();
        Campus IdentifyPortal(bool dormApi, const HttpResult& page, const HttpResult& status,
                              const HttpResult& teaching, Portal captivePortal = Portal::None);
    }
#endif
}
