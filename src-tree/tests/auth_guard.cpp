#include "web.h"
#include "srun.h"
#include "status.h"
#include "app_ui.h"
#include <arpa/inet.h>
#include <iostream>
#include <cstdlib>
#include <poll.h>
#include <sys/socket.h>
#include <thread>
#include <unistd.h>

namespace
{
    Observation::Environment environment;
    Observation::Campus nextObservation;
    Observation::InternetResult physicalCheck;
    int authCalls = 0, observationCalls = 0, physicalCalls = 0, logCalls = 0, failures = 0;
    std::string logged, receivedAcId;
    bool changeDuringDetection = false, changeDuringAuth = false;
    const std::string account = "TEST-ACCOUNT-DO-NOT-SEND";
    const std::string password = "TEST-PASSWORD-DO-NOT-SEND";
    void Check(bool ok, const char* text)
    { std::cout << (ok ? "PASS " : "FAIL ") << text << '\n'; if (!ok) ++failures; }

    // Only the two explicit fixture cases may open a socket, one each.
    uint16_t fixturePort = 0;
    int socketCount = 0;
    curl_socket_t LoopbackOnly(void*, curlsocktype purpose, curl_sockaddr* target)
    {
        if (!fixturePort || purpose != CURLSOCKTYPE_IPCXN || target->family != AF_INET ||
            target->socktype != SOCK_STREAM || target->addrlen != sizeof(sockaddr_in)) std::abort();
        const auto* peer = reinterpret_cast<const sockaddr_in*>(&target->addr);
        if (peer->sin_addr.s_addr != htonl(INADDR_LOOPBACK) ||
            peer->sin_port != htons(fixturePort) || ++socketCount != 1) std::abort();
        return socket(AF_INET, SOCK_STREAM, 0);
    }

    void TestDormLogin(const Observation::Campus& cached, int status)
    {
        int listener = socket(AF_INET, SOCK_STREAM, 0);
        sockaddr_in address{};
        address.sin_family = AF_INET;
        address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        auto* local = reinterpret_cast<sockaddr*>(&address);
        socklen_t size = sizeof(address);
        if (listener < 0 || bind(listener, local, size) || listen(listener, 1) ||
            getsockname(listener, local, &size) || !address.sin_port) std::abort();
        fixturePort = ntohs(address.sin_port);
        socketCount = 0;
        std::string request;
        std::thread server([&] {
            pollfd ready{listener, POLLIN, 0};
            if (poll(&ready, 1, 3000) <= 0) return;
            int client = accept(listener, nullptr, nullptr);
            if (client < 0) return;
            timeval timeout{2, 0};
            int enabled = 1;
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &enabled, sizeof(enabled));
            while (request.size() < 8192 && request.find("\r\n\r\n") == std::string::npos)
            {
                char chunk[1024];
                const auto n = recv(client, chunk, sizeof(chunk), 0);
                if (n <= 0) break;
                request.append(chunk, n);
            }
            // A 503 must override even an apparent success in a reflected body.
            const auto body = "dr1003({\"result\":1,\"msg\":\"private-echo " + account + " " +
                password + " 172.23.1.3 123456abcdef\"});";
            const auto response = "HTTP/1.1 " + std::to_string(status) + " Fixture\r\nContent-Length: " +
                std::to_string(body.size()) + "\r\nConnection: close\r\n\r\n" + body;
            send(client, response.data(), response.size(), 0);
            close(client);
        });
        nextObservation = cached;
        nextObservation.dormServiceStatus = 200;
        nextObservation.dormUserIp = "172.23.1.3";
        nextObservation.dormUserMac = "123456abcdef";
        physicalCheck = {};
        physicalCheck.state = Observation::Internet::Captive;
        physicalCheck.campusIntercept = true;
        const int previousLogs = logCalls, previousCalls = physicalCalls;
        const auto result = Authenticate(account, password, cached, {}, status == 503);
        fixturePort = 0;
        server.join();
        close(listener);
        Check(socketCount == 1 && physicalCalls == previousCalls + 1 && logCalls == previousLogs + 1 &&
              request.find("GET /eportal/portal/login?callback=dr1003&login_method=1&user_account=%2C0%2C" +
                           account + "&user_password=" + password +
                           "&wlan_user_ip=172.23.1.3&wlan_user_ipv6=&wlan_user_mac=123456abcdef&") == 0 &&
              request.find(cached.dormUserIp) == std::string::npos &&
              request.find(cached.dormUserMac) == std::string::npos &&
              request.find(environment.localIp) == std::string::npos &&
              request.find("\r\nHost: 172.30.255.42:801\r\n") != std::string::npos &&
              request.find("\r\nReferer: http://172.30.255.42/\r\n") != std::string::npos &&
              request.find("\r\nUser-Agent: AutoSZUWeb/") != std::string::npos,
              "one loopback login uses only the freshly confirmed portal-side address and MAC");
        if (status == 200)
            Check(result.ok && result.failure == Auth::Failure::None &&
                  Status::Get().state == Status::State::Authenticating,
                  "PC login acknowledgement awaits external verification");
        else
            Check(!result.ok && result.failure == Auth::Failure::Server &&
                  result.message.find("HTTP 503") != std::string::npos &&
                  logged.find("HTTP 503") != std::string::npos,
                  "login HTTP 503 overrides the reflected result and is reported once");
        const auto output = logged + result.message + Status::Get().detail;
        Check(output.find(account) == std::string::npos && output.find(password) == std::string::npos &&
              output.find(nextObservation.dormUserIp) == std::string::npos &&
              output.find(nextObservation.dormUserMac) == std::string::npos &&
              output.find("private-echo") == std::string::npos,
              "ePortal output and status hide credentials, terminal identifiers and raw response text");
    }
}
namespace Observation
{
    bool EnsureCurl() { return true; }
    Environment ReadEnvironment() { return environment; }
    Campus DetectCampus(const Environment&, const Operation::Cancelled&)
    {
        ++observationCalls;
        if (changeDuringDetection) environment.localIp = "192.0.2.99";
        return nextObservation;
    }
    InternetResult CheckInternet(const Environment* direct, int, bool, const Campus* campus,
        const Operation::Cancelled& cancelled)
    {
        ++physicalCalls;
        Check(direct && campus && direct->Key() == environment.Key() &&
              campus->portal == nextObservation.portal && !cancelled(),
              "fresh interception evidence uses the current physical interface and newly confirmed portal");
        return physicalCheck;
    }
    curl_slist* ConfigureDirect(CURL* curl, const Environment&, const std::string&, const std::string&)
    {
        if (!fixturePort) std::abort();
        const auto target = "::127.0.0.1:" + std::to_string(fixturePort);
        auto* mapping = curl_slist_append(nullptr, target.c_str());
        if (!mapping || curl_easy_setopt(curl, CURLOPT_OPENSOCKETFUNCTION, LoopbackOnly) ||
            curl_easy_setopt(curl, CURLOPT_PROXY, "") ||
            curl_easy_setopt(curl, CURLOPT_CONNECT_TO, mapping)) std::abort();
        return mapping;
    }
}
bool IsFirstBoot() { return false; }
namespace AppUI
{
    bool ShouldShowAuthenticationResult() { return false; }
    Button ShowMessage(const std::string&,const std::string&,bool) { return Button::Ok; }
}
void WriteAuthLog(const std::string&, bool, const std::string&, const std::string& text)
{ ++logCalls; logged = text; }
bool SrunLogin(const std::string& user, const std::string& pass, std::string& message,
               Auth::Failure& failure, const Observation::Campus& campus, const Operation::Cancelled&)
{
    ++authCalls;
    receivedAcId = campus.acId;
    if (changeDuringAuth) environment.localIp = "192.0.2.99";
    message = "invalid credentials " + user + " " + pass;
    failure = Auth::Failure::Credentials;
    return false;
}
int main()
{
    environment.interfaceName = "en-test"; environment.localIp = "192.0.2.5"; environment.router = "192.0.2.1";
    Observation::Campus context; context.env = environment;
    auto result = Authenticate(account,password,context);
    Check(result.failure == Auth::Failure::NotCampus && authCalls == 0 && observationCalls == 0 && logCalls == 0,
        "unconfirmed network cannot transmit credentials or record an auth attempt");
    context.portal = Observation::Portal::Teaching;
    context.env.localIp = "192.0.2.6";
    result = Authenticate(account,password,context);
    Check(result.failure == Auth::Failure::NotCampus && authCalls == 0,
        "Wi-Fi change between detection and login prevents credential transmission");
    context.env = environment;
    nextObservation.env = environment;
    result = Authenticate(account,password,context);
    Check(result.failure == Auth::Failure::NotCampus && observationCalls == 1 && authCalls == 0,
        "stale campus evidence must be refreshed before login");
    nextObservation.portal = Observation::Portal::Teaching;
    result = Authenticate(account,password,context);
    Check(authCalls == 1 && result.failure == Auth::Failure::Credentials,
        "confirmed portal preserves typed authentication rejection");
    Check(logged.find(account) == std::string::npos && logged.find(password) == std::string::npos &&
        result.message.find(account) == std::string::npos && result.message.find(password) == std::string::npos,
        "server-echoed credentials are removed from logs and UI");
    Check(Status::Get().authCount == 1, "only the actual authentication invocation is counted");
    nextObservation.portal = Observation::Portal::Dormitory;
    nextObservation.session = Observation::Session::Offline;
    for (bool manual : {false, true})
    {
        result = Authenticate(account,password,context,{},manual);
        Check(result.failure == Auth::Failure::SessionChanged && authCalls == 1 && logCalls == 1,
              "changing the portal during the last check cannot switch the destination for a login");
    }
    nextObservation.portal = Observation::Portal::Teaching;
    nextObservation.session = Observation::Session::Online;
    result = Authenticate(account,password,context,{},false);
    Check(result.alreadyOnline && !result.ok && authCalls == 1 && logCalls == 1,
        "session restored during portal refresh skips automatic credential submission");
    nextObservation.session = Observation::Session::Unknown;
    context.session = Observation::Session::Offline;
    result = Authenticate(account,password,context,{},false);
    Check(result.failure == Auth::Failure::SessionChanged && authCalls == 1 && logCalls == 1,
        "an earlier offline session does not authorize automatic login after its evidence disappears");
    physicalCheck.state = Observation::Internet::Online;
    result = Authenticate(account,password,context,{},false);
    Check(result.alreadyOnline && authCalls == 1 && logCalls == 1,
        "a restored physical path does not need another automatic login");
    physicalCheck = {};
    result = Authenticate(account,password,context,[] { return true; });
    Check(result.failure == Auth::Failure::Cancelled && authCalls == 1,
        "cancelled configuration prevents authentication before portal detection");
    changeDuringDetection = true;
    result = Authenticate(account,password,context);
    Check(result.failure == Auth::Failure::Cancelled && authCalls == 1 && logCalls == 1,
        "network change during portal detection prevents credential submission");
    changeDuringDetection = false; environment = context.env;
    changeDuringAuth = true;
    result = Authenticate(account,password,context);
    Check(result.failure == Auth::Failure::Cancelled && logCalls == 1 && Status::Get().authCount == 1,
        "response from an obsolete network cannot publish authentication state");
    changeDuringAuth = false; environment = context.env;
    physicalCheck.state = Observation::Internet::Captive; physicalCheck.campusIntercept = true;
    physicalCheck.acId = "19";
    context.acId = "12";
    nextObservation.acId.clear();
    result = Authenticate(account,password,context,{},false);
    Check(result.failure == Auth::Failure::Credentials && Status::Get().authCount == 2 && receivedAcId == "19",
        "fresh physical interception still permits authentication on the same portal and forwards captured ac_id");
    context.session = Observation::Session::Offline;
    nextObservation.session = Observation::Session::Offline;
    nextObservation.acId.clear();
    context.acId = "16";
    result = Authenticate(account,password,context,{},false);
    Check(receivedAcId == "16",
        "pre-submit portal refresh preserves earlier captured ac_id on the same physical network");
    nextObservation.session = Observation::Session::Online;
    const int attemptsBeforeManual = authCalls;
    const int logsBeforeManual = logCalls;
    for (const auto state : {Observation::Internet::Online, Observation::Internet::Unknown,
                             Observation::Internet::Captive})
    {
        physicalCheck = {};
        physicalCheck.state = state;
        const int previous = physicalCalls;
        result = Authenticate(account,password,context,{},true);
        Check(result.alreadyOnline && !result.ok && physicalCalls == previous + 1 &&
              authCalls == attemptsBeforeManual && logCalls == logsBeforeManual,
              "manual repair checks the online session's physical path without re-sending credentials on an untrusted redirect, timeout or 204");
    }
    physicalCheck = {};
    physicalCheck.cancelled = true;
    result = Authenticate(account,password,context,{},true);
    Check(result.failure == Auth::Failure::Cancelled && authCalls == attemptsBeforeManual,
          "a cancelled physical recheck never submits a manual login");
    physicalCheck = {};
    physicalCheck.state = Observation::Internet::Captive;
    physicalCheck.campusIntercept = true;
    physicalCheck.acId = "21";
    result = Authenticate(account,password,context,{},true);
    Check(result.failure == Auth::Failure::Credentials && authCalls == attemptsBeforeManual + 1 && receivedAcId == "21",
          "manual recovery accepts a newly verified physical interception by the same portal despite stale online status");
    const int beforeDorm = logCalls;
    context.portal = Observation::Portal::Dormitory;
    context.dormUserIp = "172.23.1.2";
    context.dormUserMac = "aabbccddeeff";
    for (bool manual : {false, true})
    {
        nextObservation = context;
        physicalCheck = {};
        physicalCheck.state = Observation::Internet::Online;
        const int before = physicalCalls;
        result = Authenticate(account, password, context, {}, manual);
        Check(result.alreadyOnline && physicalCalls == before + 1 && logCalls == beforeDorm,
              "dorm login always checks physical recovery before acting on an offline session");
        physicalCheck = {};
        for (long status : {429L, 500L, 503L, 599L})
        {
            nextObservation.dormServiceStatus = status;
            result = Authenticate(account, password, context, {}, manual);
            Check(result.failure == Auth::Failure::Server && logCalls == beforeDorm &&
                  result.message.find("HTTP " + std::to_string(status)) != std::string::npos &&
                  result.message.find("未提交") != std::string::npos,
                  "unavailable dorm service preserves the HTTP reason and skips the password request");
        }
        nextObservation.dormServiceStatus = 200;
        nextObservation.session = Observation::Session::Unknown;
        for (auto state : {Observation::Internet::Unknown, Observation::Internet::Captive})
        {
            physicalCheck.state = state;
            result = Authenticate(account, password, context, {}, manual);
            Check(result.failure == Auth::Failure::SessionChanged && logCalls == beforeDorm,
                  "unknown dorm session requires a verified physical redirect even on manual retry");
        }
        physicalCheck.campusIntercept = true;
        nextObservation.dormUserIp.clear();
        result = Authenticate(account, password, context, {}, manual);
        Check(result.failure == Auth::Failure::SessionChanged && result.message.find("地址") != std::string::npos,
              "trusted dorm redirect cannot substitute a cached campus address for missing fresh evidence");
        nextObservation.session = Observation::Session::Offline;
        nextObservation.dormUserIp = "203.0.113.5";
        result = Authenticate(account, password, context, {}, manual);
        Check(result.failure == Auth::Failure::SessionChanged && logCalls == beforeDorm,
              "public portal-supplied addresses do not authorize credential submission");
        nextObservation.dormUserIp = "172.23.1.3";
        nextObservation.dormUserMac = "invalid";
        result = Authenticate(account, password, context, {}, manual);
        Check(result.failure == Auth::Failure::SessionChanged && logCalls == beforeDorm,
              "invalid portal MAC cannot be replaced by an older value");
        physicalCheck.cancelled = true;
        nextObservation.dormUserMac.clear();
        result = Authenticate(account, password, context, {}, manual);
        Check(result.failure == Auth::Failure::Cancelled && logCalls == beforeDorm,
              "cancelled dorm physical verification cannot submit credentials");
    }
    TestDormLogin(context, 200);
    TestDormLogin(context, 503);
    return failures ? 1 : 0;
}
