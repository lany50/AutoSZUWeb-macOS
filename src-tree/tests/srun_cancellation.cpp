#include "srun.h"

#include <cstdlib>
#include <iostream>
#include <string>
#include <vector>

namespace
{
    int failures = 0;
    Observation::InternetResult fallbackCaptiveResult;
    int captiveProbeCalls = 0;
    void Check(bool passed, const char* description)
    {
        std::cout << (passed ? "PASS " : "FAIL ") << description << '\n';
        if (!passed) ++failures;
    }
    curl_socket_t ForbidSocket(void*, curlsocktype, struct curl_sockaddr*)
    { std::abort(); }
}

namespace Observation
{
    curl_slist* ConfigureDirect(CURL* curl, const Environment&, const std::string&, const std::string&)
    {
        auto* addresses = curl_slist_append(nullptr, "net.szu.edu.cn:443:127.0.0.1");
        curl_easy_setopt(curl, CURLOPT_PROXY, "");
        curl_easy_setopt(curl, CURLOPT_RESOLVE, addresses);
        curl_easy_setopt(curl, CURLOPT_OPENSOCKETFUNCTION, ForbidSocket);
        return addresses;
    }
    InternetResult CheckInternet(const Environment*, int, bool, const Campus*, const Operation::Cancelled&)
    {
        ++captiveProbeCalls;
        return fallbackCaptiveResult;
    }
}

int main()
{
    curl_global_init(CURL_GLOBAL_DEFAULT);
    Observation::Campus campus;
    campus.portal = Observation::Portal::Teaching;
    campus.env.interfaceName = "lo0";
    campus.env.localIp = "127.0.0.1";
    campus.serverIp = "127.0.0.1";
    const std::string account = "TEST-ACCOUNT-NEVER-SEND";
    const std::string password = "synthetic-password-never-send";
    for (int cancelAt = 0; cancelAt <= 3; ++cancelAt)
    {
        bool cancelled = false;
        std::vector<std::string> stages;
        SrunTesting::SetHttpTransport([&](const std::string& url, std::string& body) {
            std::string stage;
            if (url == "https://net.szu.edu.cn/")
            {
                stage = "homepage";
                body = "<html>ac_id=1</html>";
            }
            else if (url.find("/cgi-bin/get_challenge?") != std::string::npos)
            {
                stage = "challenge";
                body = R"(_({"error":"ok","challenge":"0123456789abcdef0123456789abcdef","client_ip":"192.0.2.5"}))";
            }
            else if (url.find("/cgi-bin/srun_portal?") != std::string::npos)
            {
                stage = "login";
                body = R"(_({"error":"ok","res":"ok"}))";
            }
            else std::abort();
            stages.push_back(stage);
            if (cancelAt > 0 && static_cast<int>(stages.size()) == cancelAt) cancelled = true;
            return CURLE_OK;
        });
        std::string message;
        Auth::Failure failure = Auth::Failure::None;
        const bool accepted = SrunLogin(account, password, message, failure, campus,
            [&] { return cancelled; });
        if (cancelAt == 0)
            Check(accepted && failure == Auth::Failure::None && stages.size() == 3,
                "synthetic SRun success exercises homepage, challenge, and login without any network");
        if (cancelAt == 1)
            Check(!accepted && failure == Auth::Failure::Cancelled && stages.size() == 1,
                "cancellation during homepage prevents the account-bearing challenge request");
        if (cancelAt == 2)
            Check(!accepted && failure == Auth::Failure::Cancelled && stages.size() == 2,
                "cancellation after challenge prevents the login submission");
        if (cancelAt == 3)
            Check(!accepted && failure == Auth::Failure::Cancelled && stages.size() == 3,
                "cancellation after a successful login response discards the obsolete success");
    }
    for (bool denyChallenge : {false, true})
    {
        SrunTesting::SetHttpTransport([&](const std::string& url, std::string& body) {
            if (url == "https://net.szu.edu.cn/") body = "<html>ac_id=1</html>";
            else if (url.find("/cgi-bin/get_challenge?") != std::string::npos && !denyChallenge)
                body = R"(_({"error":"ok","challenge":"0123456789abcdef0123456789abcdef","client_ip":"192.0.2.8"}))";
            else body = R"(_({"error":"reject","res":"reject","error_msg":"invalid credentials fixture-private-response"}))";
            return CURLE_OK;
        });
        std::string message;
        Auth::Failure failure = Auth::Failure::None;
        const bool ok = SrunLogin(account, password, message, failure, campus);
        Check(!ok && failure == Auth::Failure::Credentials && message.find("fixture-private") == std::string::npos,
              "SRun rejection preserves retry classification but discards untrusted response text");
    }
    SrunTesting::SetHttpTransport({});
    {
        std::string submittedUrl;
        SrunTesting::SetExchangeTransport([&](const std::string& url) -> SrunTesting::HttpExchange {
            if (url == "https://net.szu.edu.cn/")
                return {CURLE_OK, 302, "/index_12.html", ""};
            if (url == "https://net.szu.edu.cn/index_12.html")
                return {CURLE_OK, 200, "", "<html>SRun Portal</html>"};
            if (url.find("/cgi-bin/get_challenge?") != std::string::npos)
                return {CURLE_OK, 200, "", R"(_({"error":"ok","challenge":"0123456789abcdef0123456789abcdef","client_ip":"172.26.1.9"}))"};
            if (url.find("/cgi-bin/srun_portal?") != std::string::npos)
            {
                submittedUrl = url;
                return {CURLE_OK, 200, "", R"(_({"error":"ok","res":"ok"}))"};
            }
            std::abort();
        });
        std::string message;
        Auth::Failure failure = Auth::Failure::None;
        const bool ok = SrunLogin(account, password, message, failure, campus);
        Check(ok && submittedUrl.find("&ac_id=12&") != std::string::npos,
            "multi-hop redirect through /index_12.html discovers ac_id=12 instead of falling back to 1");
    }
    {
        std::string submittedUrl;
        SrunTesting::SetExchangeTransport([&](const std::string& url) -> SrunTesting::HttpExchange {
            if (url == "https://net.szu.edu.cn/")
                return {CURLE_OK, 200, "", R"(<html><script>window.location.href="/portal_entry.html";</script></html>)"};
            if (url == "https://net.szu.edu.cn/portal_entry.html")
                return {CURLE_OK, 200, "", R"(<html><script>var ac_id = "17";</script></html>)"};
            if (url.find("/cgi-bin/get_challenge?") != std::string::npos)
                return {CURLE_OK, 200, "", R"(_({"error":"ok","challenge":"0123456789abcdef0123456789abcdef","client_ip":"172.26.1.9"}))"};
            if (url.find("/cgi-bin/srun_portal?") != std::string::npos)
            {
                submittedUrl = url;
                return {CURLE_OK, 200, "", R"(_({"error":"ok","res":"ok"}))"};
            }
            std::abort();
        });
        std::string message;
        Auth::Failure failure = Auth::Failure::None;
        const bool ok = SrunLogin(account, password, message, failure, campus);
        Check(ok && submittedUrl.find("&ac_id=17&") != std::string::npos,
            "HTML/JS soft redirect on net.szu.edu.cn follows target page and discovers JS ac_id=17");
    }
    {
        bool visitedUntrusted = false;
        SrunTesting::SetExchangeTransport([&](const std::string& url) -> SrunTesting::HttpExchange {
            if (url == "https://net.szu.edu.cn/" || url == "http://net.szu.edu.cn/")
                return {CURLE_OK, 302, "https://evil.example.invalid/index_99.html", ""};
            if (url.find("evil.example.invalid") != std::string::npos)
            {
                visitedUntrusted = true;
                return {CURLE_OK, 200, "", "ac_id=99"};
            }
            if (url.find("/cgi-bin/get_challenge?") != std::string::npos)
                return {CURLE_OK, 200, "", R"(_({"error":"ok","challenge":"0123456789abcdef0123456789abcdef","client_ip":"172.26.1.9"}))"};
            if (url.find("/cgi-bin/srun_portal?") != std::string::npos)
                return {CURLE_OK, 200, "", R"(_({"error":"ok","res":"ok"}))"};
            std::abort();
        });
        std::string message;
        Auth::Failure failure = Auth::Failure::None;
        SrunLogin(account, password, message, failure, campus);
        Check(!visitedUntrusted, "ac_id discovery never follows redirects outside net.szu.edu.cn");
    }
    {
        bool loginAttempted = false;
        SrunTesting::SetExchangeTransport([&](const std::string& url) -> SrunTesting::HttpExchange {
            if (url == "https://net.szu.edu.cn/" || url == "http://net.szu.edu.cn/")
                return {CURLE_OPERATION_TIMEDOUT, 0, "", ""};
            loginAttempted = true;
            return {CURLE_OK, 200, "", ""};
        });
        std::string message;
        Auth::Failure failure = Auth::Failure::None;
        const bool ok = SrunLogin(account, password, message, failure, campus);
        Check(!ok && failure == Auth::Failure::Transport && !loginAttempted,
            "homepage transport timeout reports retryable Transport error instead of guessing ac_id=1");
    }
    {
        captiveProbeCalls = 0;
        fallbackCaptiveResult = {};
        fallbackCaptiveResult.state = Observation::Internet::Captive;
        fallbackCaptiveResult.campusIntercept = true;
        fallbackCaptiveResult.acId = "14";
        std::vector<std::string> loginUrls;
        SrunTesting::SetExchangeTransport([&](const std::string& url) -> SrunTesting::HttpExchange {
            if (url == "https://net.szu.edu.cn/" || url == "http://net.szu.edu.cn/")
                return {CURLE_OK, 200, "", "<html>default portal without ac parameter</html>"};
            if (url.find("/cgi-bin/get_challenge?") != std::string::npos)
                return {CURLE_OK, 200, "", R"(_({"error":"ok","challenge":"0123456789abcdef0123456789abcdef","client_ip":"172.26.1.9"}))"};
            if (url.find("/cgi-bin/srun_portal?") != std::string::npos)
            {
                loginUrls.push_back(url);
                if (url.find("&ac_id=1&") != std::string::npos)
                    return {CURLE_OK, 200, "", R"(_({"error":"portal_error","error_msg":"Unknow ac-type:"}))"};
                if (url.find("&ac_id=14&") != std::string::npos)
                    return {CURLE_OK, 200, "", R"(_({"error":"ok","res":"ok"}))"};
            }
            std::abort();
        });
        std::string message;
        Auth::Failure failure = Auth::Failure::None;
        const bool ok = SrunLogin(account, password, message, failure, campus);
        Check(ok && failure == Auth::Failure::None && captiveProbeCalls == 1 && loginUrls.size() == 2,
            "Unknow ac-type on fallback ac_id=1 immediately probes physical captive redirect and succeeds with real ac_id");
    }
    SrunTesting::SetExchangeTransport({});
    curl_global_cleanup();
    std::cout << "Failures: " << failures << '\n';
    return failures ? 1 : 0;
}
