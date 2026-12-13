#include "network_observation.h"

#include <arpa/inet.h>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdlib>
#include <iostream>
#include <mutex>
#include <poll.h>
#include <string>
#include <stdexcept>
#include <sys/socket.h>
#include <thread>
#include <unistd.h>
#include <utility>
#include <vector>

namespace
{
    using Clock = std::chrono::steady_clock;
    int failures = 0;
    void Check(bool passed, const char* description)
    {
        std::cout << (passed ? "PASS " : "FAIL ") << description << '\n';
        if (!passed) ++failures;
    }
    long long Elapsed(Clock::time_point start)
    { return std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now() - start).count(); }

    class Server
    {
        int listener = -1;
        std::atomic<bool> stopping{false};
        std::thread acceptThread;
        std::vector<std::thread> workers;
        std::mutex mutex;
        std::condition_variable cv;
        std::string location;
        std::string body;

        void Handle(int client)
        {
            int enabled = 1;
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &enabled, sizeof(enabled));
            timeval timeout{0, 500000};
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
            char request[4096];
            if (recv(client, request, sizeof(request), 0) <= 0) { close(client); return; }
            ++requests;
            {
                std::unique_lock<std::mutex> lock(mutex);
                cv.wait_for(lock, std::chrono::milliseconds(delayMs.load()), [&] { return stopping.load(); });
            }
            if (!stopping)
            {
                const int code = status.load();
                std::string response = "HTTP/1.1 " + std::to_string(code) + " Test\r\nContent-Length: " +
                    std::to_string(body.size()) + "\r\n";
                if (!location.empty()) response += "Location: " + location + "\r\n";
                response += "Connection: close\r\n\r\n" + body;
                send(client, response.data(), response.size(), 0);
            }
            close(client);
        }
    public:
        std::atomic<int> requests{0};
        std::atomic<int> delayMs{0};
        std::atomic<int> status{204};
        std::string url;

        Server(int delay, int responseStatus = 204, std::string redirect = {}, std::string html = {})
            : location(std::move(redirect)), body(std::move(html)), delayMs(delay), status(responseStatus)
        {
            listener = socket(AF_INET, SOCK_STREAM, 0);
            sockaddr_in address{};
            address.sin_family = AF_INET;
            address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
            if (listener < 0 || bind(listener, reinterpret_cast<sockaddr*>(&address), sizeof(address)) ||
                listen(listener, 16)) throw std::runtime_error("loopback fixture setup failed");
            socklen_t length = sizeof(address);
            getsockname(listener, reinterpret_cast<sockaddr*>(&address), &length);
            url = "http://127.0.0.1:" + std::to_string(ntohs(address.sin_port)) + "/generate_204";
            acceptThread = std::thread([this] {
                while (!stopping)
                {
                    pollfd descriptor{listener, POLLIN, 0};
                    if (poll(&descriptor, 1, 25) <= 0) continue;
                    int client = accept(listener, nullptr, nullptr);
                    if (client >= 0) workers.emplace_back([this, client] { Handle(client); });
                }
            });
        }
        ~Server()
        {
            stopping = true;
            cv.notify_all();
            if (acceptThread.joinable()) acceptThread.join();
            for (auto& worker : workers) worker.join();
            close(listener);
        }
    };
}

int main()
{
    using Observation::Internet;
    setenv("no_proxy", "127.0.0.1", 1);
    {
        Server slowA(3000), fast(50), slowB(3000);
        Observation::Testing::SetProbeUrls({slowA.url, fast.url, slowB.url});
        auto start = Clock::now();
        auto result = Observation::CheckInternet(nullptr, 3000);
        Check(result.state == Internet::Online && Elapsed(start) < 500,
            "50ms success returns within 500ms while other probes take three seconds");
        const int slowBefore = slowA.requests + slowB.requests;
        result = Observation::CheckInternet(nullptr, 3000);
        Check(result.state == Internet::Online && slowA.requests + slowB.requests == slowBefore,
            "stable monitoring reuses only the last successful endpoint");
        start = Clock::now();
        result = Observation::CheckInternet(nullptr, 3000, true, nullptr,
            [&] { return Elapsed(start) >= 100; });
        Check(result.cancelled && result.state == Internet::Unknown && result.latencyMs < 0,
            "cancellation discards an earlier success from an obsolete complete diagnosis");
    }
    {
        Server first(10), second(70), third(120);
        Observation::Testing::SetProbeUrls({first.url, second.url, third.url});
        Observation::CheckInternet();
        const int secondBefore = second.requests;
        Observation::Testing::AdvanceProbeClock(601);
        auto result = Observation::CheckInternet();
        Check(result.state == Internet::Online && second.requests == secondBefore + 1,
            "preferred endpoint rotates after ten minutes");
        first.status = 503;
        second.status = 503;
        const int thirdBefore = third.requests;
        result = Observation::CheckInternet(nullptr, 1000);
        Check(result.state == Internet::Online && third.requests > thirdBefore,
            "preferred endpoint failure expands to the other endpoints");
    }
    {
        Server first(10), second(160), third(250);
        Observation::Testing::SetProbeUrls({first.url, second.url, third.url});
        auto start = Clock::now();
        const auto result = Observation::CheckInternet(nullptr, 1000, true);
        Check(result.state == Internet::Online && Elapsed(start) >= 200 &&
              first.requests == 1 && second.requests == 1 && third.requests == 1,
            "complete diagnosis waits for and collects every configured endpoint");
    }
    {
        Server slow(3000);
        Observation::Testing::SetProbeUrls({slow.url});
        auto start = Clock::now();
        auto result = Observation::CheckInternet(nullptr, 180);
        Check(result.state == Internet::Unknown && Elapsed(start) < 450,
            "overall probe budget is honored without a hidden three-second minimum");
        start = Clock::now();
        auto cancelled = [&] { return Elapsed(start) >= 70; };
        result = Observation::CheckInternet(nullptr, 3000, false, nullptr, cancelled);
        Check(result.cancelled && result.state == Internet::Unknown && Elapsed(start) < 400,
            "network generation cancellation interrupts a pending probe promptly");
        start = Clock::now();
        const auto request = Observation::Get(slow.url, nullptr, {}, {}, 3000, cancelled);
        Check(request.error == CURLE_ABORTED_BY_CALLBACK && Elapsed(start) < 400,
            "individual portal requests support the same prompt cancellation");
    }
    {
        Server captive(0, 302, "http://172.30.255.42:801/eportal/");
        Observation::Testing::SetProbeUrls({captive.url});
        Observation::Environment physical;
        physical.interfaceName = "lo0";
        physical.localIp = "127.0.0.1";
        Observation::Campus campus;
        campus.portal = Observation::Portal::Dormitory;
        campus.env = physical;
        auto result = Observation::CheckInternet(nullptr, 500, false, &campus);
        Check(result.state == Internet::Captive && !result.campusIntercept,
            "default-route redirects do not authorize campus authentication");
        result = Observation::CheckInternet(&physical, 500, false, &campus);
        Check(result.state == Internet::Captive && result.campusIntercept,
            "confirmed physical campus redirect is recognized as an authentication intercept");
        campus.env.localIp = "127.0.0.2";
        result = Observation::CheckInternet(&physical, 500, false, &campus);
        Check(!result.campusIntercept, "stale campus context cannot authorize a redirect");
    }
    {
        Server unrelated(0, 302, "http://net.szu.edu.cn.example.invalid/");
        Observation::Testing::SetProbeUrls({unrelated.url});
        Observation::Environment physical;
        physical.interfaceName = "lo0";
        physical.localIp = "127.0.0.1";
        Observation::Campus campus;
        campus.portal = Observation::Portal::Teaching;
        campus.env = physical;
        const auto result = Observation::CheckInternet(&physical, 500, false, &campus);
        Check(result.state == Internet::Captive && !result.campusIntercept,
            "a domain containing the campus name does not count as a trusted campus redirect");
    }
    Check(!Observation::IsTeachingResponse(R"({"error":"ok","online_ip":null,"user_name":42})"),
        "malformed teaching session fields cannot claim an online campus session");
    Check(Observation::IsTeachingResponse(R"({"error":"ok","online_ip":"192.0.2.1","user_name":"synthetic"})"),
        "typed teaching session fields identify an online campus session");
    {
        using Observation::Portal;
        using Observation::Session;
        using Observation::Testing::IdentifyPortal;
        const auto response = [](std::string body) {
            Observation::HttpResult result;
            result.status = 200;
            result.error = CURLE_OK;
            result.body = std::move(body);
            return result;
        };
        const auto page = response("<html><head><title>portal</title>\r\n<!--Dr.COMWebLoginID_1.htm-->"
            "\r\n<script src=\"a41.js?version=123\"></script></head></html>");
        const auto teaching = response(R"({"error":"not_online_error"})");
        const auto teachingOnline = response(R"({"error":"ok","online_ip":"172.26.178.254","user_name":"synthetic"})");
        const auto offline = response("  dr1003({\"result\":0});\r\n");
        const auto online = response("dr1003({\"result\":1,\"NID\":\"\xC9\xEE\xDB\xDA\"})");
        const auto teachingSelected = IdentifyPortal(false, page, offline, teaching);
        Check(teachingSelected.portal == Portal::Teaching && teachingSelected.session == Session::Offline,
            "teaching Wi-Fi reaching campus-intranet dorm port 80 static page must stay teaching when port 801 is unavailable");
        const auto dormRedirectSelected = IdentifyPortal(false, page, offline, teaching, Portal::Dormitory);
        Check(dormRedirectSelected.portal == Portal::Dormitory && dormRedirectSelected.session == Session::Offline,
            "unavailable port 801 still selects dorm when a physical captive redirect points to 172.30.255.42");
        const auto teachingOnlineWins = IdentifyPortal(true, page, offline, teachingOnline);
        Check(teachingOnlineWins.portal == Portal::Teaching && teachingOnlineWins.session == Session::Online,
            "an active SRun teaching session is not overridden by an unauthenticated dorm portal response");
        const auto recovered = IdentifyPortal(false, page, online, teaching);
        Check(recovered.portal == Portal::Dormitory && recovered.session == Session::Online,
            "GB18030 display fields in an active dorm session select dorm and preserve its online result");
        const auto missingStatus = IdentifyPortal(false, page, {}, teaching, Portal::Dormitory);
        Check(missingStatus.portal == Portal::Dormitory && missingStatus.session == Session::Unknown,
            "a dorm captive redirect keeps dorm selected with unknown session when chkstatus times out");
        const auto full = response(R"(dr1003({"result":1,"uid":"synthetic","v4ip":"192.0.2.1","AC":"controller","ss4":"test"}))");
        const auto missingPage = IdentifyPortal(false, {}, full, teaching);
        Check(missingPage.portal == Portal::Dormitory && missingPage.session == Session::Online &&
              IdentifyPortal(false, {}, full, {}).portal == Portal::None,
            "a full Dr.COM session can select dorm without the page only on an independently confirmed campus");
        Check(IdentifyPortal(true, {}, offline, {}).session == Session::Offline &&
              IdentifyPortal(true, {}, online, {}).session == Session::Online,
            "the SZU page configuration on port 801 corroborates both dorm session states");
        const auto terminal = response(R"(dr1003({"result":0,"v46ip":"172.19.3.4","ss5":"10.9.8.7","v4ip":"192.168.0.2","ss4":"0a:0b:0c:0d:0e:0f"}))");
        const auto dorm = IdentifyPortal(true, {}, terminal, teaching, Portal::Dormitory);
        Check(dorm.dormUserIp == "172.19.3.4" && dorm.dormUserMac == "0a0b0c0d0e0f",
            "NAT: the fresh Dr.COM address and normalized MAC follow the desktop login page");
        const auto other = IdentifyPortal(true, {}, terminal, teaching, Portal::Teaching);
        Check(other.portal == Portal::Teaching && other.dormUserIp.empty() && other.dormUserMac.empty(),
            "a teaching redirect overrides reachable dorm settings and discards dorm terminal fields");
        const auto loginPage = response("<html><head><title>portal</title><!--Dr.COMWebLoginID_0.htm-->"
            "<script src=\"a41.js\"></script></head><script>var ss3='AC130304';ss4=\"0A0B0C0D0E0F\";</script></html>");
        const auto shortReply = IdentifyPortal(true, loginPage, offline, {});
        Check(shortReply.dormUserIp == "172.19.3.4" && shortReply.dormUserMac == "0A0B0C0D0E0F",
            "a short offline reply gets terminal details from the recognized login page");
        const auto bad = response(R"(dr1003({"result":0,"v4ip":"10.0.0.1&foo=x","ss5":1,"ss4":"abcdefg12345","ss3":"notanip!"}))");
        const auto invalid = IdentifyPortal(true, response("<html>var v4ip='10.1.2.3';</html>"), bad, {});
        Check(invalid.dormUserIp.empty() && invalid.dormUserMac.empty() &&
              IdentifyPortal(true, {}, offline, {}).dormUserIp.empty(),
            "terminal details cannot leak across cycles or come from malformed fields or unrelated HTML");
        Check(IdentifyPortal(false, page, offline, {}).portal == Portal::None &&
              IdentifyPortal(false, {}, offline, teaching).portal == Portal::Teaching,
            "a vendor page alone cannot establish SZU identity and generic offline JSON cannot select dorm");
        for (const auto* body : {"dr1003({\"result\":\"0\"})", "dr1003({\"result\":false})",
                                 "dr1003({\"result\":2})", "{\"result\":0}", "cb({\"result\":0})",
                                 "dr1003({\"result\":0});other()", "dr1003({\"a\":{\"result\":0}})"})
            Check(IdentifyPortal(true, page, response(body), {}).session == Session::Unknown,
                "wrong callback, invalid type, or unrelated field keeps a verified dorm session unknown");
        auto failed = offline;
        failed.status = 503;
        Check(IdentifyPortal(true, page, failed, teaching).session == Session::Unknown,
            "HTTP errors carrying valid-looking JSON cannot authorize dorm login");
        failed = offline;
        failed.error = CURLE_PARTIAL_FILE;
        Check(IdentifyPortal(true, page, failed, {}).session == Session::Unknown,
            "a partial dorm status response cannot report a session");
        Check(IdentifyPortal(false, response("<html><!--Dr.COMWebLoginID_0.htm--></html>"),
                offline, teaching).portal == Portal::Teaching,
            "a generic page containing a template-name substring is not the dormitory homepage");
    }
    {
        Observation::Environment before;
        before.interfaceName = "en0";
        before.localIp = "192.0.2.2";
        auto after = before;
        after.defaultInterface = "utun-test";
        Check(before.Key() != after.Key(), "default route changes invalidate network evidence");
        after = before;
        after.dnsServers = {"192.0.2.53"};
        Check(before.Key() != after.Key(), "DNS changes invalidate network evidence");
        Server fast(50), other(150);
        Observation::Testing::SetProbeUrls({fast.url, other.url});
        Observation::Campus context;
        context.env = before;
        Observation::CheckInternet(nullptr, 1000, false, &context);
        const int earlier = other.requests;
        context.env = after;
        Observation::CheckInternet(nullptr, 1000, false, &context);
        Check(other.requests > earlier, "network changes invalidate default-route endpoint preference");
        auto linkLocal = before;
        linkLocal.localIp.clear();
        linkLocal.linkLocalOnly = true;
        auto offlineEmpty = before;
        offlineEmpty.localIp.clear();
        Check(linkLocal.Key() != offlineEmpty.Key(), "DHCP pending link-local state is distinct from an inactive interface");
    }
    {
        Check(Observation::ExtractAcId("https://net.szu.edu.cn/srun_portal_pc?ac_id=12&theme=szu") == "12" &&
            Observation::ExtractAcId("url=https%3A%2F%2Fnet.szu.edu.cn%2Fsrun_portal_pc%3Fac_id%3D17%26ip%3D1") == "17" &&
            Observation::ExtractAcId("https://net.szu.edu.cn/index_9.html?wlanuserip=172.26.1.2") == "9" &&
            Observation::ExtractAcId("<script>var ac_id = \"21\";</script>") == "21" &&
            Observation::ExtractAcId(R"({"acid": 15})") == "15",
            "SRun ac_id is extracted from query params, URL-encoded redirects, index_N.html paths, and JS config");
        Check(Observation::ExtractAcId("mac_id=99&myindex_8.html&ac_id=0&ac_id=1234567").empty(),
            "substring false positives and out-of-range ac_id values are rejected");
    }
    {
        Observation::Environment physical;
        physical.interfaceName = "lo0";
        physical.localIp = "127.0.0.1";
        Observation::Campus teachingCampus;
        teachingCampus.portal = Observation::Portal::Teaching;
        teachingCampus.env = physical;

        Server teaching302(0, 302, "https://net.szu.edu.cn/index_12.html?wlanuserip=172.26.1.2");
        Observation::Testing::SetProbeUrls({teaching302.url});
        auto result = Observation::CheckInternet(&physical, 500, false, &teachingCampus);
        Check(result.state == Internet::Captive && result.campusIntercept && result.acId == "12",
            "physical 302 redirect to net.szu.edu.cn/index_N.html authorizes teaching login and captures ac_id");

        Server teachingHtml200(0, 200, {},
            R"(<html><head><meta http-equiv="refresh" content="0;url=https://net.szu.edu.cn/srun_portal_pc?ac_id=15&theme=szu"></head></html>)");
        Observation::Testing::SetProbeUrls({teachingHtml200.url});
        result = Observation::CheckInternet(&physical, 500, false, &teachingCampus);
        Check(result.state == Internet::Captive && result.campusIntercept && result.acId == "15",
            "physical HTTP 200 meta-refresh stub to net.szu.edu.cn is recognized and captures ac_id");

        Observation::Campus dormCampus;
        dormCampus.portal = Observation::Portal::Dormitory;
        dormCampus.env = physical;
        Server dormJs200(0, 200, {},
            R"(<html><script>top.self.location.href='http://172.30.255.42/a79.htm';</script></html>)");
        Observation::Testing::SetProbeUrls({dormJs200.url});
        result = Observation::CheckInternet(&physical, 500, false, &dormCampus);
        Check(result.state == Internet::Captive && result.campusIntercept,
            "physical HTTP 200 JS redirect to 172.30.255.42 is recognized as a dorm intercept");

        Server spoofHtml200(0, 200, {},
            R"(<html><script>window.location.href='https://net.szu.edu.cn.example.invalid/index_12.html';</script></html>)");
        Observation::Testing::SetProbeUrls({spoofHtml200.url});
        result = Observation::CheckInternet(&physical, 500, false, &teachingCampus);
        Check(!result.campusIntercept && result.acId.empty(),
            "spoofed domain in HTTP 200 JS redirect never counts as a campus intercept");
    }
    std::cout << "Failures: " << failures << '\n';
    return failures ? 1 : 0;
}
