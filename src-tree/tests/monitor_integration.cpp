#include "monitor_cycle.h"
#include "dormitory_retry.h"
#include "monitor_schedule.h"
#include "proxy_auth.h"
#include "auth_attempt.h"
#include "wake_signal.h"
#include <cstdio>
#include <filesystem>
#include <sys/wait.h>
#include <unistd.h>

namespace
{
    int failures = 0;
    void Check(bool condition, const char* message)
    {
        std::printf("%s %s\n", condition ? "PASS" : "FAIL", message);
        if (!condition) ++failures;
    }
}

int main()
{
    Observation::Campus campus;
    campus.portal = Observation::Portal::Teaching;
    Observation::InternetResult current, direct;
    Auth::RetryPolicy retry;
    long long now = 100;
    int portalCalls = 0, currentCalls = 0, directCalls = 0;
    bool cancelled = false, cancelDuringPortal = false;
    Monitor::Sources sources{
        [&] { ++currentCalls; return current; },
        [&] { ++portalCalls; if (cancelDuringPortal) cancelled = true; return campus; },
        [&](const Observation::Campus&) { ++directCalls; return direct; },
        [&] { return now; }, [&] { return cancelled; }
    };
    const auto cycle = [&](bool enabled = true, bool manual = false, bool refresh = false) {
        return Monitor::Observe(enabled, manual, refresh, campus, retry, sources);
    };
    Check(cycle(false).action == Monitor::Action::Paused && currentCalls == 0,
        "disabled monitoring performs no network operations");
    direct.dnsFailures = 3;
    Check(cycle().action == Monitor::Action::Uncertain,
        "DNS failure with reachable campus never requests authentication");
    direct.dnsFailures = 0;
    Check(cycle().action == Monitor::Action::Uncertain,
        "all external probes timing out remains uncertain");
    campus.session = Observation::Session::Online;
    Check(cycle().action == Monitor::Action::Uncertain,
        "online portal session with broken upstream remains uncertain");
    campus.session = Observation::Session::Offline;
    direct.campusIntercept = true;
    direct.acId = "18";
    direct.redirectUrl = "https://net.szu.edu.cn/index_18.html";
    const auto withDirectAcId = cycle();
    Check(withDirectAcId.action == Monitor::Action::Authenticate &&
          withDirectAcId.campus.acId == "18" &&
          withDirectAcId.campus.redirectUrl == "https://net.szu.edu.cn/index_18.html",
        "explicit offline portal session allows automatic authentication and inherits physical captive ac_id");
    direct = {};
    // A tunnel may come back before the same campus Wi-Fi has recovered.
    current.state = Observation::Internet::Online;
    auto recovery = [&] { return Monitor::Observe(true, false, false, campus, retry, sources, true); };
    portalCalls = directCalls = 0;
    Check(recovery().action == Monitor::Action::Authenticate && portalCalls == 1 && directCalls == 1,
          "a proxy 204 after rejoin cannot mask a freshly offline teaching session and failing physical path");
    campus.session = Observation::Session::Online;
    Check(recovery().action == Monitor::Action::Uncertain, "proxy alone cannot certify the teaching Wi-Fi after rejoin");
    direct.state = Observation::Internet::Online;
    Check(recovery().action == Monitor::Action::Healthy, "the later verified campus cycle can rearm recovery");
    campus.portal = Observation::Portal::None; directCalls = portalCalls = 0;
    Check(recovery().action == Monitor::Action::Healthy && directCalls == 0 && portalCalls == 0,
          "stable hotspot needs no extra portal or physical probes");
    current = {}; direct = {};
    campus.portal = Observation::Portal::Dormitory;
    campus.session = Observation::Session::Unknown;
    direct.state = Observation::Internet::Captive;
    Check(cycle().action == Monitor::Action::Uncertain,
        "unverified redirect cannot authorize credential submission");
    direct.campusIntercept = true;
    Check(cycle().action == Monitor::Action::Authenticate,
        "verified physical campus redirect permits authentication");
    direct.campusIntercept = false;
    direct.state = Observation::Internet::Online;
    Check(cycle().action == Monitor::Action::PathProblem,
        "working direct path avoids an unnecessary login");
    current.state = Observation::Internet::Online;
    portalCalls = 0; directCalls = 0;
    Check(cycle().action == Monitor::Action::Healthy && portalCalls == 0 && directCalls == 0,
        "stable online cycle skips portal and direct probes");
    Check(cycle(true, false, true).action == Monitor::Action::Healthy && portalCalls == 1,
        "network event refreshes campus evidence once");
    campus.session = Observation::Session::Offline; direct = {}; directCalls = 0;
    Check(cycle(true, false, true).action == Monitor::Action::Authenticate && directCalls == 1,
        "a fresh dormitory sign-in page and failed physical check override a tunnel 204 after wake");
    const auto cachedOffline = campus;
    campus.session = Observation::Session::Online; portalCalls = 0; directCalls = 0;
    Check(Monitor::Observe(true, false, false, cachedOffline, retry, sources).action ==
            Monitor::Action::Healthy && portalCalls == 1 && directCalls == 0,
        "a previous sign-in page gets refreshed and cannot authorize another login once the portal is online");
    campus.session = Observation::Session::Offline; direct.state = Observation::Internet::Online;
    Check(cycle(true, false, true).action == Monitor::Action::Healthy,
        "a working physical path avoids a dormitory login even when the tunnel and portal disagree");
    Check(cycle(false, true).action == Monitor::Action::Authenticate,
        "explicit manual request remains available with automatic mode disabled");
    current = {}; direct = {}; campus.session = Observation::Session::Offline;
    retry.Fail(Auth::Failure::Transport, now);
    Check(cycle().action == Monitor::Action::Cooling, "injected clock observes retry cooldown");
    current.state = Observation::Internet::Online;
    Check(cycle().action == Monitor::Action::Cooling,
        "a working tunnel cannot reset a dormitory authentication cooldown while physical access still fails");
    direct.state = Observation::Internet::Online;
    Check(cycle().action == Monitor::Action::Healthy,
        "physical recovery is observed during an authentication cooldown");
    current = {}; direct = {};
    now += 5;
    Check(cycle().action == Monitor::Action::Authenticate, "injected clock releases cooldown at deadline");
    for (bool cooling : {false, true})
    {
        retry.Fail(Auth::Failure::UnknownAcType, now);
        if (cooling) { retry.blocked = false; retry.nextAttempt = now + 300; }
        campus.portal = Observation::Portal::Teaching;
        Check(cycle().action == (cooling ? Monitor::Action::Cooling : Monitor::Action::NeedUser),
            "the teaching controller error is retained while observing the teaching portal");
        campus.portal = Observation::Portal::Dormitory;
        Check(cycle().action == Monitor::Action::Authenticate && retry.failure == Auth::Failure::None,
            "fresh dormitory evidence releases a teaching-specific block or scheduled retry in the same cycle");
    }
    retry.Fail(Auth::Failure::UnknownAcType, now);
    campus.session = Observation::Session::Online; current.state = Observation::Internet::Online;
    portalCalls = 0;
    Check(cycle().action == Monitor::Action::Healthy && portalCalls == 0 && retry.blocked,
        "a cached dormitory observation alone cannot clear the teaching controller block");
    campus.session = Observation::Session::Offline; current = {};
    for (auto failure : {Auth::Failure::Credentials, Auth::Failure::AccountRestricted})
    {
        retry.Fail(failure, now);
        Check(cycle().action == Monitor::Action::NeedUser && retry.blocked && retry.failure == failure,
            "account or password restrictions survive a freshly confirmed dormitory portal");
    }
    retry.Reset(); cancelled = true;
    {
        using Auth::Failure;
        Monitor::DormitoryRetry dorm;
        const auto decide = [&](bool manual = false) {
            return Monitor::Decide(true, manual, campus, current, direct, dorm.policy, now);
        };
        const Auth::DormitoryGuard server{Failure::Server, 74, false, "1"};
        dorm.Sync(server, now);
        Check(decide() == Monitor::Action::Cooling && dorm.policy.Remaining(now) == 74 &&
              decide(true) == Monitor::Action::Authenticate,
              "a manual 503 postpones automatic dorm login for the remaining time only");
        dorm.Sync(server, now + 5);
        Check(dorm.policy.Remaining(now + 5) == 69, "the same receipt cannot move the retry deadline");
        dorm.Sync({Failure::Credentials, 0, false, "2"}, now);
        Check(decide() == Monitor::Action::NeedUser && decide(true) == Monitor::Action::Authenticate,
              "an explicit rejection supersedes a 503 cooldown and leaves manual repair available");
        campus.session = Observation::Session::Online;
        current.state = Observation::Internet::Online;
        Check(decide() == Monitor::Action::Healthy && dorm.policy.blocked,
              "a phone-restored online session is healthy without vouching for a saved password");
        current = {};
        campus.session = Observation::Session::Offline;
        dorm.Sync({Failure::None, 0, true, "3"}, now);
        Check(decide() == Monitor::Action::Authenticate && dorm.detail.empty(),
              "the next outage may authenticate after a new acceptance of the saved credential");
        dorm.policy.Fail(Failure::AccountRestricted, now);
        dorm.Sync({Failure::None, 0, true, "3"}, now);
        Check(dorm.policy.blocked, "an old success cannot erase a subsequent account restriction");
        dorm.Sync({Failure::None, 42, true, "4"}, now);
        Check(decide() == Monitor::Action::Cooling && dorm.policy.Remaining(now) == 42,
              "a just accepted manual login releases the restriction but allows activation time");
        dorm = {};
        dorm.policy.Fail(Failure::Server, now);
        dorm.policy.Fail(Failure::Server, now + 120);
        dorm.Sync({Failure::Server, 120, false, "4"}, now + 120);
        Check(dorm.policy.Remaining(now + 120) == 240, "shared cooldown preserves the resident's longer backoff");
    }
    currentCalls = 0;
    Check(cycle().cancelled && currentCalls == 0, "settings event cancels a cycle before probing");
    cancelled = false; cancelDuringPortal = true; directCalls = 0;
    Check(cycle().cancelled && directCalls == 0, "network event during portal read discards cycle results");
    cancelDuringPortal = false; cancelled = false;
    Monitor::UncertainSchedule uncertainty;
    Check(uncertainty.Next() == 2 && uncertainty.Next() == 5 && uncertainty.Next() == 30 && uncertainty.Next() == 30,
        "uncertain failures follow two-second five-second then thirty-second checks");
    uncertainty.Reset();
    Check(uncertainty.Next() == 2, "new network restarts finite uncertainty rechecks");
    const auto generation = WakeSignal::Generation();
    WakeSignal::Notify(WakeSignal::Settings);
    WakeSignal::Take();
    Check(WakeSignal::Generation() != generation, "consuming wake events preserves cancellation generation");
    const auto controls = WakeSignal::ControlGeneration();
    WakeSignal::Notify(WakeSignal::Network);
    Check(WakeSignal::ControlGeneration() == controls, "a route transition does not consume a settings or wake event");
    WakeSignal::Notify(WakeSignal::Wake);
    Check(WakeSignal::ControlGeneration() != controls, "a wake invalidates a pending tunnel transition");
    using Observation::Session;
    using Observation::Internet;
    using Monitor::Action;
    Check(!ProxyAuth::Investigate(Action::Waiting, false, false, Session::Unknown, Internet::Unknown) &&
        ProxyAuth::Investigate(Action::Waiting, false, true, Session::Unknown, Internet::Unknown) &&
        ProxyAuth::Investigate(Action::Waiting, true, false, Session::Unknown, Internet::Unknown),
        "a hidden portal needs a campus hint or a manual request for proxy-assisted discovery");
    Check(!ProxyAuth::Investigate(Action::Uncertain, false, true, Session::Online, Internet::Unknown) &&
        !ProxyAuth::Investigate(Action::Healthy, false, true, Session::Unknown, Internet::Online) &&
        !ProxyAuth::Investigate(Action::PathProblem, false, true, Session::Unknown, Internet::Unknown),
        "healthy, already online and working direct connections do not trigger proxy-assisted discovery");
    Check(ProxyAuth::Investigate(Action::Waiting, true, false, Session::Unknown, Internet::Online) &&
        !ProxyAuth::Investigate(Action::Waiting, false, true, Session::Unknown, Internet::Online),
        "a successful proxy probe does not mask an explicit manual request to reach a hidden portal");

    char directory[] = "/tmp/autoszu-auth-lock-XXXXXX";
    if (!mkdtemp(directory)) return 2;
    {
        Auth::Attempt first(directory);
        Check(first.Acquired() && Status::Get().authInProgress, "authentication lock owns status until verification ends");
        Status::RequestManualAuth();
        Check(!Status::ManualAuthPending(), "repeated clicks during authentication are merged");
        Auth::Attempt second(directory);
        Check(!second.Acquired(), "same-process concurrent authentication is rejected");
        const pid_t child = fork();
        if (child == 0)
        {
            Status::EndAuth();
            Auth::Attempt cli(directory);
            _exit(cli.Acquired() ? 1 : 0);
        }
        int status = -1;
        if (child > 0) waitpid(child, &status, 0);
        Check(child > 0 && WIFEXITED(status) && WEXITSTATUS(status) == 0,
            "CLI process cannot authenticate while resident owns verification lock");
    }
    Check(!Status::Get().authInProgress, "authentication scope releases UI busy status");
    {
        Auth::Attempt next(directory);
        Check(next.Acquired(), "authentication lock is reusable after completion");
    }
    std::filesystem::remove_all(directory);
    return failures ? 1 : 0;
}
