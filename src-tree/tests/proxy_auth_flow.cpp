#include "verified_auth.h"
#include "event_history.h"
#include "file_path.h"
#include "notify.h"
#include "proxy_pause.h"
#include "proxy_tunnel.h"
#include "status.h"
#include "web.h"

#include <algorithm>
#include <cstdio>
#include <unistd.h>

namespace
{
    enum class Interrupt { None, Settings, PhysicalNetwork };
    struct Connectivity
    {
        bool defaultOnline = true;
        bool physicalOnline = true;
    };
    struct Fixture
    {
        Observation::Environment network;
        Observation::Portal initialPortal = Observation::Portal::Teaching;
        Observation::Portal portal = Observation::Portal::Teaching;
        Observation::Session session = Observation::Session::Offline;
        Auth::Failure first = Auth::Failure::Transport;
        Auth::Failure second = Auth::Failure::None;
        ProxyPause::BeginResult pause = ProxyPause::BeginResult::Paused;
        bool restoreFails = false;
        bool managedTunnel = true;
        bool manual = false;
        bool directOnline = false;
        bool directIntercept = false;
        Connectivity beforePause, afterRestore;
        Interrupt interrupt = Interrupt::None;
        std::vector<std::string> steps, events;
        int notifications = 0;

        Fixture()
        {
            network.interfaceName = "en0"; network.localIp = "192.0.2.2"; network.router = "192.0.2.1";
            network.physicalNetworkSignature = "aabbccdd";
            network.defaultInterface = "utun1"; network.tunnelDefault = true;
        }
    } fixture;
    int failures = 0;
    fs::path directory;

    void Check(bool ok, const char* label)
    {
        if (ok) return;
        ++failures; std::fprintf(stderr, "FAIL %s\n", label);
        for (const auto& step : fixture.steps) std::fprintf(stderr, " %s", step.c_str());
        std::fprintf(stderr, "\n");
    }
    void Step(const std::string& step)
    {
        fixture.steps.push_back(step);
        Check(Status::Get().authInProgress, "authentication lock is held across every network operation");
    }
    Auth::Verified Run(bool investigate = false)
    {
        Auth::Route route;
        Observation::Campus campus;
        campus.env = route.env;
        campus.portal = investigate ? Observation::Portal::None : fixture.initialPortal;
        Observation::CampusHint hint(directory);
        const auto result = Auth::RunVerifiedAuth("fixture-user", "fixture-password", campus,
            fixture.manual, route, hint, true, investigate);
        Check(!Status::Get().authInProgress, "authentication lock released");
        return result;
    }
}

fs::path GetConfigPath() { return directory / "fixture-settings.json"; }
void History::Record(const std::string& kind, const std::string&, const std::string&)
{ fixture.events.push_back(kind); }
void Notify::Post(const std::string&, const std::string&, bool) { ++fixture.notifications; }
Observation::Environment Observation::ReadEnvironment() { return fixture.network; }
std::optional<ProxyTunnel::Connection> ProxyTunnel::Connected()
{
    if (fixture.managedTunnel && fixture.network.tunnelDefault) return Connection{"fixture-profile"};
    return std::nullopt;
}
ProxyPause::Session::~Session() = default;
ProxyPause::BeginResult ProxyPause::Session::Pause(const Operation::Cancelled& cancelled)
{
    Step("pause");
    Check(!cancelled(), "pause starts on the original network");
    used = fixture.pause == BeginResult::Paused;
    if (used)
    {
        fixture.network.tunnelDefault = false;
        fixture.network.defaultInterface = fixture.network.interfaceName;
        WakeSignal::Notify(WakeSignal::Network);
    }
    return fixture.pause;
}
ProxyPause::RestoreResult ProxyPause::Session::Restore()
{
    if (!used) return RestoreResult::NotNeeded;
    Step("restore");
    used = false;
    if (fixture.restoreFails) return RestoreResult::Failed;
    fixture.network.tunnelDefault = true;
    fixture.network.defaultInterface = "utun2"; // macOS may allocate a different tun device.
    WakeSignal::Notify(WakeSignal::Network);
    return RestoreResult::Restored;
}
Observation::Campus Observation::DetectCampus(const Environment& env, const Operation::Cancelled& cancelled)
{
    Step(env.tunnelDefault ? "session-recheck" : "identify");
    Check(env.Key() == fixture.network.Key() && !cancelled(), "portal checks start on the live route");
    Campus campus;
    campus.env = env; campus.portal = fixture.portal; campus.session = fixture.session;
    if (fixture.interrupt == Interrupt::Settings) WakeSignal::Notify(WakeSignal::Settings);
    if (fixture.interrupt == Interrupt::PhysicalNetwork)
    {
        fixture.network.physicalNetworkSignature = "another-network";
        WakeSignal::Notify(WakeSignal::Network);
    }
    return campus;
}
Observation::InternetResult Observation::CheckInternet(const Environment* direct, int, bool,
    const Campus* campus, const Operation::Cancelled& cancelled)
{
    Check(!cancelled() && campus, "network checks use a live route");
    InternetResult result;
    const auto& connectivity = fixture.network.defaultInterface == "utun2"
        ? fixture.afterRestore : fixture.beforePause;
    if (!fixture.network.tunnelDefault)
    {
        Step("direct-probe");
        Check(direct && direct->Key() == fixture.network.Key(), "paused probe binds the physical interface");
        result.state = fixture.directOnline ? Internet::Online :
            (fixture.directIntercept ? Internet::Captive : Internet::Unknown);
        result.campusIntercept = fixture.directIntercept;
    }
    else if (!direct)
    {
        Step("default-probe");
        Check(campus && campus->env.Key() == fixture.network.Key(), "default probe uses the active route");
        result.state = connectivity.defaultOnline ? Internet::Online : Internet::Unknown;
    }
    else
    {
        Step("comparison-probe");
        Check(direct->Key() == fixture.network.Key(), "physical comparison uses the active network");
        result.state = connectivity.physicalOnline ? Internet::Online : Internet::Unknown;
    }
    return result;
}
Auth::Result Authenticate(const std::string& user, const std::string& password, const Observation::Campus& campus,
    const Operation::Cancelled& cancelled, bool manual)
{
    Step(fixture.network.tunnelDefault ? "first-login" : "direct-login");
    const bool forced = fixture.manual && (fixture.network.tunnelDefault || fixture.first != Auth::Failure::None);
    Check(!cancelled() && campus.Confirmed() && campus.env.Key() == fixture.network.Key() &&
        manual == forced && user == "fixture-user" && password == "fixture-password",
        "credentials are submitted only to a confirmed current portal");
    Auth::Result result;
    result.failure = fixture.network.tunnelDefault ? fixture.first : fixture.second;
    if (result.failure == Auth::Failure::Server) result.message = "E2901 ldap_bind error";
    result.ok = result.failure == Auth::Failure::None;
    return result;
}

int main()
{
    Auth::Verified reported;
    reported.auth.alreadyOnline = true;
    Check(!reported.CommandSucceeded(), "CLI cannot declare a successful repair from the portal session alone");
    reported.current.state = Observation::Internet::Online;
    Check(reported.CommandSucceeded(), "CLI can confirm an existing session when external verification passed");
    reported.restoreFailed = true;
    Check(!reported.CommandSucceeded(), "CLI cannot declare success if the original proxy was not restored");
    reported = {}; reported.auth.ok = true;
    Check(reported.CommandSucceeded() && !reported.Recovered(),
        "CLI separately reports accepted credentials and pending internet verification");
    using Steps = std::vector<std::string>;
    const Steps retry{"first-login","pause","identify","direct-probe","direct-login","restore","default-probe"};
    char path[] = "/tmp/autoszu-proxy-flow-XXXXXX";
    if (!mkdtemp(path)) return 2;
    directory = path;

    for (bool manual : {false, true})
    {
        fixture = {}; fixture.first = Auth::Failure::UnknownAcType; fixture.manual = manual;
        const auto result = Run();
        Check(fixture.steps == retry && result.auth.ok && result.pauseAttempted &&
            result.current.state == Observation::Internet::Online,
            "unknown ac-type gets one verified retry, then an external check with the proxy back on");
    }
    for (Auth::Failure rejection : {Auth::Failure::Credentials, Auth::Failure::AccountRestricted})
    {
        fixture = {}; fixture.first = rejection;
        Check(Run().auth.failure == rejection && fixture.steps == Steps{"first-login"},
            "an explicit credential or account rejection does not toggle the proxy");
    }
    fixture = {}; fixture.first = Auth::Failure::None;
    Check(Run().auth.ok && fixture.steps == Steps{"first-login","default-probe"},
        "a normal success never pauses the tunnel");
    for (auto session : {Observation::Session::Unknown, Observation::Session::Offline, Observation::Session::Online})
    {
        fixture = {}; fixture.first = Auth::Failure::None;
        fixture.initialPortal = fixture.portal = Observation::Portal::Dormitory;
        fixture.beforePause = {true, false}; fixture.session = session;
        const auto dorm = Run();
        Check(dorm.auth.ok && dorm.Recovered() == (session == Observation::Session::Online) &&
            fixture.steps == Steps{"first-login","default-probe","comparison-probe","session-recheck"},
            "a proxy 204 only verifies dormitory recovery when either the physical path or the session confirms it");
    }
    fixture = {}; fixture.first = Auth::Failure::None;
    fixture.initialPortal = fixture.portal = Observation::Portal::Dormitory;
    const auto workingDorm = Run();
    Check(workingDorm.Recovered() && fixture.steps == Steps{"first-login","default-probe","comparison-probe"},
        "a working physical path verifies dormitory recovery without an extra session query or tunnel pause");
    fixture = {}; fixture.portal = Observation::Portal::Dormitory; fixture.afterRestore = {true, false};
    const auto discoveredDorm = Run(true);
    Check(discoveredDorm.auth.ok && !discoveredDorm.Recovered() && discoveredDorm.dormitoryVerificationPending &&
        fixture.steps == Steps{"pause","identify","direct-probe","direct-login","restore",
            "default-probe","comparison-probe","session-recheck"},
        "a dormitory portal first discovered after pausing is verified on the restored route");
    fixture = {}; fixture.managedTunnel = false;
    Check(!Run().pauseAttempted && fixture.steps == Steps{"first-login"}, "an unmanaged tunnel is untouched");
    fixture = {}; fixture.pause = ProxyPause::BeginResult::Failed;
    Check(Run().auth.failure == Auth::Failure::Transport && fixture.steps == Steps{"first-login","pause"},
        "a refused stop preserves the original failure and sends no second login");
    for (auto interrupt : {Interrupt::Settings, Interrupt::PhysicalNetwork})
    {
        fixture = {}; fixture.interrupt = interrupt;
        Check(Run().auth.failure == Auth::Failure::Cancelled &&
            fixture.steps == Steps{"first-login","pause","identify","restore"} && fixture.network.tunnelDefault,
            "settings or physical network changes cancel the retry and restore the proxy");
    }
    fixture = {}; fixture.portal = Observation::Portal::None;
    Check(Run(true).auth.failure == Auth::Failure::NotCampus && fixture.steps == Steps{"pause","identify","restore"},
        "a discovery-only retry that cannot confirm the portal submits no credentials");
    for (bool manual : {false, true})
    {
        fixture = {}; fixture.manual = manual; fixture.portal = Observation::Portal::Dormitory;
        const auto changed = Run();
        Check(changed.auth.failure == Auth::Failure::SessionChanged && changed.sessionUncertain &&
            fixture.steps == Steps{"first-login","pause","identify","direct-probe","restore"},
            "a different portal after pausing the proxy requires a new observation before login");
    }
    fixture = {}; fixture.first = Auth::Failure::SessionChanged;
    Check(Run().sessionUncertain && fixture.steps == Steps{"first-login"},
        "an inconclusive pre-submit recheck schedules observation without pausing the proxy");
    fixture = {}; fixture.first = Auth::Failure::Server; fixture.session = Observation::Session::Online;
    const auto firstServerError = Run();
    Check(firstServerError.auth.failure == Auth::Failure::Server &&
        firstServerError.auth.message == "E2901 ldap_bind error" && !firstServerError.auth.alreadyOnline &&
        !firstServerError.Recovered() && fixture.steps == Steps{"first-login","pause","identify","direct-probe","restore"},
        "an online label without physical internet cannot erase the first SRun server rejection");
    fixture = {}; fixture.manual = true; fixture.first = Auth::Failure::Server;
    fixture.session = Observation::Session::Online; fixture.directIntercept = true;
    Check(Run().auth.ok && fixture.steps == retry,
        "a fresh same-portal redirect after the pause allows one guarded manual retry");
    fixture = {}; fixture.directOnline = true; fixture.afterRestore.defaultOnline = false;
    const auto online = Run();
    Check(online.auth.alreadyOnline && online.current.state == Observation::Internet::Unknown &&
        online.direct.state == Observation::Internet::Online &&
        fixture.steps == Steps{"first-login","pause","identify","direct-probe","restore","default-probe","comparison-probe"},
        "working direct internet skips the second login and distinguishes a broken restored proxy");
    fixture = {}; fixture.second = Auth::Failure::UnknownAcType;
    Check(Run().auth.failure == Auth::Failure::UnknownAcType &&
        fixture.steps == Steps(retry.begin(), retry.end() - 1),
        "a repeat rejection restores the profile after exactly one fallback");
    fixture = {}; fixture.restoreFails = true;
    const auto failed = Run();
    Check(failed.restoreFailed && fixture.notifications == 1 &&
        std::count(fixture.events.begin(), fixture.events.end(), "proxy-restore-failed") == 1 &&
        fixture.steps == Steps(retry.begin(), retry.end() - 1) && failed.current.state == Observation::Internet::Unknown,
        "an unconfirmed restoration reports the failure without declaring the final route online");

    fixture = {}; fixture.first = Auth::Failure::None;
    fixture.beforePause = {false, true};
    const auto brokenProxy = Run();
    Check(brokenProxy.auth.ok && !brokenProxy.pauseAttempted &&
        brokenProxy.direct.state == Observation::Internet::Online &&
        fixture.steps == Steps{"first-login","default-probe","comparison-probe"},
        "an accepted login with working physical internet leaves the proxy alone");

    for (bool directAlreadyWorks : {false, true})
    {
        fixture = {}; fixture.first = Auth::Failure::None; fixture.beforePause = {false, false};
        fixture.directOnline = directAlreadyWorks;
        fixture.session = directAlreadyWorks ? Observation::Session::Unknown : Observation::Session::Online;
        const auto accepted = Run();
        Check(accepted.pauseAttempted && (accepted.auth.ok || accepted.auth.alreadyOnline) &&
            accepted.current.state == Observation::Internet::Online &&
            fixture.steps == Steps{"first-login","default-probe","comparison-probe","pause","identify",
                "direct-probe","restore","default-probe"},
            "an accepted login and failed checks trigger direct verification without resubmitting an online session");
    }

    fixture = {}; fixture.first = Auth::Failure::None; fixture.beforePause = {false, false}; fixture.manual = true;
    fixture.afterRestore = {false, false};
    const auto retried = Run();
    Check(retried.auth.ok && retried.pauseAttempted && retried.current.state == Observation::Internet::Unknown &&
        retried.direct.state == Observation::Internet::Unknown &&
        fixture.steps == Steps{"first-login","default-probe","comparison-probe","pause","identify","direct-probe",
            "direct-login","restore","default-probe","comparison-probe"},
        "fresh offline evidence allows one repeat of an accepted login even if both final checks still fail");

    fixture = {}; fixture.first = Auth::Failure::None; fixture.beforePause = {false, false}; fixture.manual = true;
    fixture.session = Observation::Session::Unknown;
    const auto uncertain = Run();
    Check(uncertain.pauseAttempted && fixture.network.tunnelDefault &&
        std::count(fixture.steps.begin(), fixture.steps.end(), "first-login") == 1 &&
        std::count(fixture.steps.begin(), fixture.steps.end(), "direct-login") == 0 &&
        std::count(fixture.steps.begin(), fixture.steps.end(), "restore") == 1,
        "a manual request accepted before the pause cannot force reauthentication on uncertain direct evidence");

    std::filesystem::remove_all(directory);
    if (failures == 0) std::puts("PASS verified proxy authentication and restoration flows");
    return failures ? 1 : 0;
}
