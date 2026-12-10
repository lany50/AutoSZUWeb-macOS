#include "srun.h"
#include "internal/curl_cancel.h"
#include <curl/curl.h>
#include <nlohmann/json.hpp>
#include <openssl/evp.h>
#include <openssl/hmac.h>
#include <openssl/sha.h>
#include <string>
#include <vector>
#include <cstring>
#include <cctype>

#ifdef AUTOSZUWEB_AUTH_TESTING
#include <cstdlib>
#include <utility>
namespace SrunTesting
{
    namespace
    {
        HttpTransport transport;
        ExchangeTransport exchangeTransport;
    }
    void SetHttpTransport(HttpTransport value)
    {
        exchangeTransport = {};
        transport = std::move(value);
    }
    void SetExchangeTransport(ExchangeTransport value)
    {
        transport = {};
        exchangeTransport = std::move(value);
    }
    HttpExchange Perform(const std::string& url, std::string& body)
    {
        if (exchangeTransport)
        {
            auto out = exchangeTransport(url);
            body = out.body;
            return out;
        }
        if (!transport) std::abort();
        HttpExchange out;
        out.code = transport(url, body);
        out.body = body;
        return out;
    }
}
#endif

// SRun (深澜) 教学/办公区认证协议实现
// 关键步骤: get_challenge → 用 challenge 构造加密载荷 → srun_portal 登录。
// 全部请求复用同一个 curl 句柄并启用 Cookie 引擎, 与参考实现同 session 行为一致。
namespace
{
    const std::string SRUN_BASE_URL = "https://net.szu.edu.cn";
    const char* SRUN_ALPHA = "LVoJPiCN2R8G90yg+hmFHuacZ1OWMnrsSTXkYpUq/3dlbfKwv6xztjI7DeBE45QA";
    const char* STANDARD_ALPHA = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    const uint32_t UINT32_MASK = 0xFFFFFFFFu;

    // curl 写回调 —— 将响应数据追加到 string
    static size_t WriteCallback(void* contents, size_t size, size_t nmemb, void* userp)
    {
        if (size && nmemb > 65536 / size) return 0;
        if (static_cast<std::string*>(userp)->size() + size * nmemb > 65536) return 0;
        ((std::string*)userp)->append((char*)contents, size * nmemb);
        return size * nmemb;
    }

    // 字节 → 十六进制小写字符串
    static std::string ToHex(const unsigned char* data, size_t len)
    {
        static const char* digits = "0123456789abcdef";
        std::string out;
        out.reserve(len * 2);
        for (size_t i = 0; i < len; ++i)
        {
            out += digits[data[i] >> 4];
            out += digits[data[i] & 0x0F];
        }
        return out;
    }

    // 每 4 字节小端拼为一个 uint32, 可选末尾追加原始字节长度
    static std::vector<uint32_t> Words(const std::string& content, bool include_length)
    {
        std::vector<uint32_t> values;
        const unsigned char* data = (const unsigned char*)content.data();
        size_t len = content.size();
        for (size_t index = 0; index < len; index += 4)
        {
            uint32_t v = 0;
            for (int offset = 0; offset < 4; ++offset)
            {
                size_t i = index + offset;
                v |= (uint32_t)(i < len ? data[i] : 0) << (offset * 8);
            }
            values.push_back(v);
        }
        if (include_length)
            values.push_back((uint32_t)len);
        return values;
    }

    // XXTEA 兼容加密
    static std::string XEncode(const std::string& content, const std::string& key)
    {
        if (content.empty())
            return "";

        std::vector<uint32_t> values = Words(content, true);
        std::vector<uint32_t> key_values = Words(key, false);
        while (key_values.size() < 4)
            key_values.push_back(0);

        int n = (int)values.size() - 1;
        uint32_t z = values[n];
        uint32_t y = values[0];
        const uint32_t delta = 0x9E3779B9;
        uint32_t total = 0;
        int rounds = 6 + 52 / (n + 1);

        while (rounds > 0)
        {
            total = (total + delta) & UINT32_MASK;
            uint32_t e = (total >> 2) & 3;
            for (int p = 0; p < n; ++p)
            {
                y = values[p + 1];
                uint32_t mixed = ((z >> 5) ^ ((y << 2) & UINT32_MASK)) & UINT32_MASK;
                mixed = (mixed + (((y >> 3) ^ ((z << 4) & UINT32_MASK)) ^ (total ^ y))) & UINT32_MASK;
                mixed = (mixed + (key_values[(p & 3) ^ e] ^ z)) & UINT32_MASK;
                values[p] = (values[p] + mixed) & UINT32_MASK;
                z = values[p];
            }
            y = values[0];
            uint32_t mixed = ((z >> 5) ^ ((y << 2) & UINT32_MASK)) & UINT32_MASK;
            mixed = (mixed + (((y >> 3) ^ ((z << 4) & UINT32_MASK)) ^ (total ^ y))) & UINT32_MASK;
            mixed = (mixed + (key_values[(n & 3) ^ e] ^ z)) & UINT32_MASK;
            values[n] = (values[n] + mixed) & UINT32_MASK;
            z = values[n];
            rounds--;
        }

        std::string output;
        output.reserve(values.size() * 4);
        for (uint32_t value : values)
        {
            output.push_back((char)(value & 0xFF));
            output.push_back((char)((value >> 8) & 0xFF));
            output.push_back((char)((value >> 16) & 0xFF));
            output.push_back((char)((value >> 24) & 0xFF));
        }
        return output;
    }

    // 标准 Base64 → SRun 自定义字母表
    static std::string SrunBase64(const std::string& in)
    {
        if (in.empty())
            return "";
        std::vector<unsigned char> buf(4 * ((in.size() + 2) / 3) + 1);
        int outlen = EVP_EncodeBlock(buf.data(), (const unsigned char*)in.data(), (int)in.size());
        std::string encoded((const char*)buf.data(), (size_t)outlen);
        for (char& c : encoded)
        {
            const char* p = std::strchr(STANDARD_ALPHA, c);
            if (p)
                c = SRUN_ALPHA[p - STANDARD_ALPHA];
        }
        return encoded;
    }

    // HMAC-MD5, key=challenge, msg=password, 输出十六进制
    static std::string HmacMd5Hex(const std::string& key, const std::string& data)
    {
        unsigned char digest[EVP_MAX_MD_SIZE];
        unsigned int len = 0;
        HMAC(EVP_md5(), key.data(), (int)key.size(),
             (const unsigned char*)data.data(), data.size(), digest, &len);
        return ToHex(digest, len);
    }

    static std::string Sha1Hex(const std::string& data)
    {
        unsigned char digest[SHA_DIGEST_LENGTH];
        SHA1((const unsigned char*)data.data(), data.size(), digest);
        return ToHex(digest, SHA_DIGEST_LENGTH);
    }

    static size_t HeaderCallback(char* ptr, size_t size, size_t nmemb, void* userp)
    {
        const size_t bytes = size * nmemb;
        if (!userp || bytes < 9 || bytes >= 4096) return bytes;
        std::string line(ptr, bytes);
        std::string prefix = Observation::Detail::Lower(std::string_view(line).substr(0, 9));
        if (prefix == "location:")
            *static_cast<std::string*>(userp) = std::string(Observation::Detail::TrimView(std::string_view(line).substr(9)));
        return bytes;
    }

    // Verified TLS and bounded requests share the same in-memory cookie session.
    static bool HttpGet(CURL* curl, const std::string& url, std::string& body, std::string& err,
                         Auth::Failure& failure, const Operation::Cancelled& cancelled,
                         long* statusOut = nullptr, std::string* locationOut = nullptr)
    {
        body.clear();
        if (statusOut) *statusOut = 0;
        if (locationOut) locationOut->clear();
        if (Operation::IsCancelled(cancelled))
        {
            failure = Auth::Failure::Cancelled;
            err = Auth::FailureName(failure);
            return false;
        }
        if (!curl)
        {
            err = "curl 初始化失败";
            return false;
        }
        std::string headerLocation;
        curl_easy_setopt(curl, CURLOPT_URL, url.c_str());
        curl_easy_setopt(curl, CURLOPT_WRITEFUNCTION, WriteCallback);
        curl_easy_setopt(curl, CURLOPT_WRITEDATA, &body);
        curl_easy_setopt(curl, CURLOPT_HEADERFUNCTION, HeaderCallback);
        curl_easy_setopt(curl, CURLOPT_HEADERDATA, &headerLocation);
        curl_easy_setopt(curl, CURLOPT_FOLLOWLOCATION, 0L);
        curl_easy_setopt(curl, CURLOPT_SSL_VERIFYPEER, 1L);
        curl_easy_setopt(curl, CURLOPT_SSL_VERIFYHOST, 2L);
        curl_easy_setopt(curl, CURLOPT_CONNECTTIMEOUT, 3L);
        curl_easy_setopt(curl, CURLOPT_TIMEOUT, 6L);
        curl_easy_setopt(curl, CURLOPT_NOSIGNAL, 1L);
        Operation::ConfigureCancellation(curl, cancelled);
        curl_easy_setopt(curl, CURLOPT_USERAGENT,
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/124 Safari/537.36");
#ifdef AUTOSZUWEB_AUTH_TESTING
        const auto exchange = SrunTesting::Perform(url, body);
        CURLcode res = exchange.code;
        long simulatedStatus = exchange.status;
        headerLocation = exchange.location;
#else
        CURLcode res = Operation::Perform(curl, cancelled);
#endif
        if (res == CURLE_ABORTED_BY_CALLBACK || Operation::IsCancelled(cancelled))
        {
            failure = Auth::Failure::Cancelled;
            err = Auth::FailureName(failure);
            return false;
        }
        if (res != CURLE_OK)
        {
            failure = Auth::Failure::Transport;
            err = curl_easy_strerror(res);
            return false;
        }
        long status = 0;
#ifdef AUTOSZUWEB_AUTH_TESTING
        status = simulatedStatus;
#else
        curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &status);
        if (headerLocation.empty())
        {
            char* redirect = nullptr;
            curl_easy_getinfo(curl, CURLINFO_REDIRECT_URL, &redirect);
            if (redirect) headerLocation = redirect;
        }
#endif
        if (statusOut) *statusOut = status;
        if (locationOut) *locationOut = headerLocation;
        if (status >= 500)
        {
            failure = Auth::Failure::Server;
            err = "认证服务 HTTP " + std::to_string(status);
            return false;
        }
        if (status >= 400)
        {
            failure = Auth::Failure::Protocol;
            err = "认证接口 HTTP " + std::to_string(status);
            return false;
        }
        return true;
    }

    // URL 编码参数值
    static std::string UrlEscape(CURL* curl, const std::string& value)
    {
        char* escaped = curl_easy_escape(curl, value.c_str(), 0);
        if (!escaped)
            return value;
        std::string out(escaped);
        curl_free(escaped);
        return out;
    }

    // 解析 jsonpReturn( {...} ) 外层, 返回内层 JSON
    static nlohmann::json ParseJsonp(const std::string& text)
    {
        size_t start = text.find('(');
        size_t end = text.rfind(')');
        if (start == std::string::npos || end == std::string::npos || end <= start)
            throw std::runtime_error("响应格式错误");
        return nlohmann::json::parse(text.substr(start + 1, end - start - 1));
    }

    static std::string ResolveSameHostSrunUrl(const std::string& baseUrl, std::string_view target)
    {
        const auto trimmed = Observation::Detail::TrimView(target);
        if (trimmed.empty()) return {};
        CURLU* parsed = curl_url();
        if (!parsed) return {};
        std::string resolved;
        if (curl_url_set(parsed, CURLUPART_URL, baseUrl.c_str(), 0) == CURLUE_OK &&
            curl_url_set(parsed, CURLUPART_URL, std::string(trimmed).c_str(), 0) == CURLUE_OK)
        {
            char* scheme = nullptr;
            char* host = nullptr;
            char* full = nullptr;
            curl_url_get(parsed, CURLUPART_SCHEME, &scheme, 0);
            curl_url_get(parsed, CURLUPART_HOST, &host, 0);
            if (scheme && host)
            {
                const auto lowerScheme = Observation::Detail::Lower(scheme);
                const auto lowerHost = Observation::Detail::Lower(host);
                if ((lowerScheme == "https" || lowerScheme == "http") &&
                    lowerHost == "net.szu.edu.cn" &&
                    curl_url_get(parsed, CURLUPART_URL, &full, 0) == CURLUE_OK && full)
                    resolved = full;
            }
            curl_free(scheme);
            curl_free(host);
            curl_free(full);
        }
        curl_url_cleanup(parsed);
        return resolved;
    }

    // 从物理拦截证据或同域多跳首页发现 ac_id；网络超时直接报告 Transport 以便快速重试。
    static bool DiscoverAcId(CURL* curl, const Observation::Campus& context,
                             std::string& acIdOut, bool& defaultedOut,
                             std::string& errOut, Auth::Failure& failureOut,
                             const Operation::Cancelled& cancelled)
    {
        defaultedOut = false;
        if (!context.acId.empty())
        {
            acIdOut = context.acId;
            return true;
        }
        if (!context.redirectUrl.empty())
        {
            auto extracted = Observation::ExtractAcId(context.redirectUrl);
            if (!extracted.empty())
            {
                acIdOut = std::move(extracted);
                return true;
            }
        }
        std::string currentUrl = SRUN_BASE_URL + "/";
        std::string candidateAcId;
        bool receivedAnyResponse = false;
        Auth::Failure lastFailure = Auth::Failure::Transport;
        std::string lastError = "门户首页无响应";

        for (int hop = 0; hop < 5 && !currentUrl.empty(); ++hop)
        {
            std::string body, err, location;
            long status = 0;
            Auth::Failure hopFailure = Auth::Failure::Protocol;
            if (!HttpGet(curl, currentUrl, body, err, hopFailure, cancelled, &status, &location))
            {
                if (hopFailure == Auth::Failure::Cancelled || Operation::IsCancelled(cancelled))
                {
                    failureOut = Auth::Failure::Cancelled;
                    errOut = Auth::FailureName(failureOut);
                    return false;
                }
                lastFailure = hopFailure;
                lastError = err;
                break;
            }
            receivedAnyResponse = true;
            std::string nextUrl;
            if (status >= 300 && status < 400 && !location.empty())
                nextUrl = ResolveSameHostSrunUrl(currentUrl, location);
            else
            {
                auto fromBody = Observation::ExtractAcId(body);
                if (!fromBody.empty())
                {
                    acIdOut = std::move(fromBody);
                    return true;
                }
                const auto softTarget = Observation::ExtractSoftRedirectTarget(body);
                if (!softTarget.empty())
                    nextUrl = ResolveSameHostSrunUrl(currentUrl, softTarget);
            }
            if (!nextUrl.empty() && candidateAcId.empty())
                candidateAcId = Observation::ExtractAcId(nextUrl);
            if (nextUrl.empty() || nextUrl == currentUrl)
                break;
            currentUrl = std::move(nextUrl);
        }

        if (!candidateAcId.empty())
        {
            acIdOut = std::move(candidateAcId);
            return true;
        }
        if (!receivedAnyResponse)
        {
            failureOut = lastFailure;
            errOut = lastError;
            return false;
        }
        acIdOut = "1";
        defaultedOut = true;
        return true;
    }

    // 判定 srun_portal 响应是否成功: error==ok / res==ok / st==1 (含布尔 true)
    static bool PortalSuccess(const nlohmann::json& resp)
    {
        if (resp.value("error", "") == "ok" || resp.value("res", "") == "ok")
            return true;
        if (resp.contains("st"))
        {
            const auto& st = resp["st"];
            if (st.is_number_integer())
                return st.get<int>() == 1;
            if (st.is_boolean())
                return st.get<bool>();
            if (st.is_string())
                return st.get<std::string>() == "1";
        }
        return false;
    }

    static bool SubmitSrunWithAcId(CURL* curl, const std::string& account,
                                   const std::string& password, const std::string& ac_id,
                                   std::string& message, Auth::Failure& failure,
                                   const Operation::Cancelled& cancelled)
    {
        failure = Auth::Failure::Protocol;
        std::string challenge_url = SRUN_BASE_URL + "/cgi-bin/get_challenge?callback=_&username="
            + UrlEscape(curl, account) + "&ip=";
        std::string body, err;
        if (!HttpGet(curl, challenge_url, body, err, failure, cancelled))
        {
            message = "获取挑战失败: " + err;
            return false;
        }
        nlohmann::json data = ParseJsonp(body);
        std::string error = data.value("error", "");
        std::string challenge = data.value("challenge", "");
        std::string client_ip = data.value("client_ip", "");
        if (!error.empty() && error != "ok")
        {
            const auto reason = data.value("error_msg", error);
            failure = Auth::ClassifyRejection(reason);
            message = error == "E2901" || error == "e2901" ?
                "教学区认证服务器拒绝挑战请求 [E2901]" : "教学区认证服务器拒绝挑战请求";
            return false;
        }
        if (challenge.empty() || client_ip.empty())
        {
            message = "认证服务器未返回 challenge 或客户端 IP";
            return false;
        }

        // 构造加密载荷: info + chksum
        std::string password_md5 = HmacMd5Hex(challenge, password);
        nlohmann::ordered_json info_json = {
            {"username", account}, {"password", password},
            {"ip", client_ip}, {"acid", ac_id}, {"enc_ver", "srun_bx1"}
        };
        std::string info = "{SRBX1}" + SrunBase64(XEncode(info_json.dump(), challenge));
        // chksum: challenge 逐段前置
        std::string checksum_source =
            challenge + account + challenge + password_md5 + challenge + ac_id
            + challenge + client_ip + challenge + "200" + challenge + "1"
            + challenge + info;
        std::string checksum = Sha1Hex(checksum_source);

        // 提交登录
        std::string portal_url = SRUN_BASE_URL + "/cgi-bin/srun_portal"
            + "?callback=_&action=login"
            + "&username=" + UrlEscape(curl, account)
            + "&password=" + UrlEscape(curl, "{MD5}" + password_md5)
            + "&os=Windows&name=Windows&double_stack=0"
            + "&info=" + UrlEscape(curl, info)
            + "&chksum=" + UrlEscape(curl, checksum)
            + "&ac_id=" + UrlEscape(curl, ac_id)
            + "&ip=" + UrlEscape(curl, client_ip)
            + "&n=200&type=1";

        std::string portal_body, portal_err;
        if (!HttpGet(curl, portal_url, portal_body, portal_err, failure, cancelled))
        {
            message = "登录请求失败: " + portal_err;
            return false;
        }
        nlohmann::json resp = ParseJsonp(portal_body);
        if (PortalSuccess(resp))
        {
            message = "教学 / 办公区认证成功";
            failure = Auth::Failure::None;
            return true;
        }
        const auto reason = resp.value("error_msg", resp.value("error", resp.value("res", "认证失败")));
        failure = Auth::ClassifyRejection(reason);
        const auto code = resp.value("error", "");
        message = code == "E2901" || code == "e2901" ?
            "教学区认证服务器拒绝登录 [E2901]" : "教学区认证服务器拒绝登录";
        return false;
    }
}

bool SrunLogin(const std::string& account, const std::string& password, std::string& message,
               Auth::Failure& failure, const Observation::Campus& context,
               const Operation::Cancelled& cancelled)
{
    failure = Auth::Failure::Protocol;
    CURL* curl = curl_easy_init();
    if (!curl)
    {
        message = "curl 初始化失败";
        return false;
    }
    // 启用内存 Cookie 引擎, 全流程共享会话
    curl_easy_setopt(curl, CURLOPT_COOKIEFILE, "");
    auto* resolves = Observation::ConfigureDirect(curl, context.env,
        "net.szu.edu.cn", context.serverIp);

    bool ok = false;
    message = "认证失败";
    try
    {
        std::string ac_id, discoverErr;
        bool defaultedAcId = false;
        if (!DiscoverAcId(curl, context, ac_id, defaultedAcId, discoverErr, failure, cancelled))
        {
            message = failure == Auth::Failure::Cancelled
                ? discoverErr
                : "获取挑战失败: " + discoverErr;
        }
        else
        {
            ok = SubmitSrunWithAcId(curl, account, password, ac_id, message, failure, cancelled);
            if (!ok && failure == Auth::Failure::UnknownAcType && defaultedAcId &&
                !Operation::IsCancelled(cancelled))
            {
                const auto direct = Observation::CheckInternet(&context.env, 1500, false, &context, cancelled);
                if (Operation::IsCancelled(cancelled) || direct.cancelled)
                {
                    failure = Auth::Failure::Cancelled;
                    message = Auth::FailureName(failure);
                }
                else if (direct.campusIntercept && !direct.acId.empty() && direct.acId != ac_id)
                {
                    ok = SubmitSrunWithAcId(curl, account, password, direct.acId, message, failure, cancelled);
                }
            }
            if (ok && Operation::IsCancelled(cancelled))
            {
                ok = false;
                failure = Auth::Failure::Cancelled;
                message = Auth::FailureName(failure);
            }
        }
    }
    catch (const std::exception&)
    {
        failure = Auth::Failure::Protocol;
        message = "教学区认证响应解析失败";
    }

    curl_easy_cleanup(curl);
    curl_slist_free_all(resolves);
    return ok;
}
