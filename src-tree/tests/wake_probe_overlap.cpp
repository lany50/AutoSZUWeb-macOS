#include "monitor_cycle.h"

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <future>
#include <mutex>
#include <thread>

namespace
{
    using namespace std::chrono_literals;
    using namespace Observation;
    using namespace Monitor;

    void Check(bool ok, const char* what)
    {
        if (!ok) { std::fprintf(stderr, "FAIL %s\n", what); std::exit(1); }
    }

    // Observe overlap through explicit dependencies. The timeout only breaks
    // a deadlock in a broken implementation. No elapsed time determines success.
    struct Gate
    {
        std::mutex mutex;
        std::condition_variable cv;
        bool open = false;
        void Signal()
        {
            { std::lock_guard<std::mutex> guard(mutex); open = true; }
            cv.notify_all();
        }
        void Wait(const char* what)
        {
            std::unique_lock<std::mutex> lock(mutex);
            if (!cv.wait_for(lock, 15s, [&]{ return open; })) {
                std::fprintf(stderr, "FAIL waiting for %s\n", what); std::exit(1);
            }
        }
    };

    Campus Teaching()
    {
        Campus c;
        c.portal = Portal::Teaching; c.session = Session::Online; c.acId = "23";
        c.env.interfaceName = "en0"; c.env.localIp = "192.0.2.10"; c.env.router = "192.0.2.1";
        c.env.physicalNetworkSignature = "test-campus";
        return c;
    }
    InternetResult Path(Internet state)
    {
        InternetResult r; r.state = state; return r;
    }
    long long Now() { return 100; }

    void Wake(bool failed)
    {
        auto cached = Teaching(), fresh = cached; fresh.acId = "42";
        Gate started, portal;
        std::atomic<int> currentCount{0}, campusCount{0}, directCount{0};
        Sources s{
            [&] { ++currentCount; started.Signal(); portal.Wait("wake portal");
                  return Path(failed ? Internet::Unknown : Internet::Online); },
            [&] { ++campusCount; started.Wait("wake default probe"); portal.Signal(); return fresh; },
            [&](const Campus& seen) { ++directCount; Check(seen.acId == "42", "wake direct uses fresh portal");
                                    return Path(Internet::Unknown); },
            Now, []{return false;}
        };
        Auth::RetryPolicy retry;
        const auto result = Observe(true,false,true,cached,retry,s,false,ProbeTiming::WakeRefresh);
        Check(!result.cancelled && currentCount == 1 && campusCount == 1 && directCount == (failed ? 1 : 0),
              "wake overlaps scheduled probes and adds no physical probe on healthy campus");
        Check(result.action == (failed ? Action::Uncertain : Action::Healthy), "wake preserves decision");
    }

    void Recheck(bool currentRecovered)
    {
        auto cached = Teaching(), fresh = cached; fresh.acId.clear(); fresh.evidence = "fresh fixture";
        Gate started, direct;
        std::atomic<int> directCount{0};
        Sources s{
            [&]{ started.Signal(); direct.Wait("direct probe while default is pending");
                 return Path(currentRecovered ? Internet::Online : Internet::Unknown); },
            [&]{ started.Wait("recheck default probe"); return fresh; },
            [&](const Campus& seen){
                ++directCount;
                Check(seen.evidence == fresh.evidence && seen.acId.empty(), "physical probe receives this cycle's portal");
                auto p = Path(Internet::Captive); p.campusIntercept = true;
                p.acId = "44"; p.redirectUrl = "https://net.szu.edu.cn/?ac_id=44";
                direct.Signal(); return p;
            }, Now, []{return false;}
        };
        Auth::RetryPolicy retry;
        const auto c = Observe(true,false,true,cached,retry,s,false,ProbeTiming::Recheck);
        Check(!c.cancelled && directCount == 1, "same teaching network starts one concurrent physical probe");
        if (currentRecovered)
            Check(c.action == Action::Healthy && !c.direct.campusIntercept && c.campus.acId.empty() &&
                  c.campus.redirectUrl.empty(), "unused physical result does not change healthy decision or portal metadata");
        else
            Check(c.action == Action::Uncertain && c.campus.acId == "44" &&
                  c.campus.redirectUrl == "https://net.szu.edu.cn/?ac_id=44",
                  "an online teaching session is not reauthenticated and fresh trusted redirect data is retained");
    }

    void Fallback(Campus fresh, Internet current, int expectedCalls, Action expectedAction)
    {
        const auto cached = Teaching();
        std::atomic<int> calls{0};
        fresh.evidence = "new observation";
        Sources s{[&]{return Path(current);}, [&]{return fresh;}, [&](const Campus& seen){
            ++calls;
            Check(seen.evidence == fresh.evidence && seen.portal == fresh.portal &&
                  seen.env.Key() == fresh.env.Key(), "no reuse of old campus in fallback");
            return Path(Internet::Unknown);
        }, Now, []{return false;}};
        Auth::RetryPolicy retry;
        const auto c = Observe(true,false,true,cached,retry,s,false,ProbeTiming::Recheck);
        Check(!c.cancelled && c.action == expectedAction && calls == expectedCalls,
              "portal or physical identity change preserves conditional probe and decision");
    }

    void Counts()
    {
        auto campus = Teaching();
        for (auto timing : {ProbeTiming::Serial, ProbeTiming::WakeRefresh, ProbeTiming::Recheck}) {
            std::atomic<int> defaults{0}, portals{0}, directs{0};
            Sources s{[&]{++defaults;return Path(Internet::Online);},[&]{++portals;return campus;},
                      [&](const Campus&){++directs;return Path(Internet::Online);}, Now, []{return false;}};
            Auth::RetryPolicy retry;
            Check(Observe(false,false,true,campus,retry,s,false,timing).action == Action::Paused &&
                  defaults == 0 && portals == 0 && directs == 0, "disabled monitoring performs no probes");
            Check(Observe(true,false,false,campus,retry,s,false,timing).action == Action::Healthy &&
                  defaults == 1 && portals == 0 && directs == 0, "ordinary stable cycle remains a single default probe");
            Check(Observe(true,true,true,campus,retry,s,false,timing).action == Action::Authenticate &&
                  defaults == 2 && portals == 1 && directs == 0, "manual operation retains its original probe sequence");
        }
    }

    void Cancel()
    {
        const auto campus = Teaching();
        Gate defaultStarted, cancellationSignalled, allowDefaultExit;
        std::atomic<bool> cancelled{false}, currentDone{false};
        std::atomic<int> directCount{0};
        Sources s{
            [&]{defaultStarted.Signal(); allowDefaultExit.Wait("permission for cancelled probe to finish");
                currentDone = true; auto p = Path(Internet::Online); p.cancelled = true; return p;},
            [&]{defaultStarted.Wait("started probe before portal detects cancellation");
                cancelled = true; cancellationSignalled.Signal(); return campus;},
            [&](const Campus&){++directCount;return Path(Internet::Online);},
            Now, [&]{return cancelled.load();}
        };
        Auth::RetryPolicy retry;
        auto run = std::async(std::launch::async, [&]{
            return Observe(true,false,true,campus,retry,s,false,ProbeTiming::Recheck);
        });
        cancellationSignalled.Wait("simulated network change");
        Check(run.wait_for(0s) != std::future_status::ready, "Observe waits for the cancelled worker");
        allowDefaultExit.Signal();
        auto c = run.get();
        Check(currentDone && c.cancelled && directCount == 0 && c.action != Action::Authenticate,
              "cancelled observation joins started work, skips direct and cannot authorize login");
    }

    void CancelPhysical()
    {
        const auto campus = Teaching();
        Gate started, physicalDone;
        std::atomic<bool> defaultDone{false};
        Sources s{
            [&]{started.Signal(); physicalDone.Wait("cancelled physical probe");
                defaultDone = true; return Path(Internet::Online);},
            [&]{started.Wait("default before physical cancellation"); return campus;},
            [&](const Campus&){auto p = Path(Internet::Unknown); p.cancelled = true;
                physicalDone.Signal(); return p;}, Now, []{return false;}
        };
        Auth::RetryPolicy retry;
        auto c = Observe(true,false,true,campus,retry,s,false,ProbeTiming::Recheck);
        Check(defaultDone && c.cancelled && c.action != Action::Healthy,
              "cancelled concurrent physical probe invalidates an apparently healthy default path");
    }

    long long Sample(ProbeTiming timing)
    {
        const auto campus = Teaching();
        Sources s{[]{std::this_thread::sleep_for(100ms);return Path(Internet::Unknown);},
                  [&]{std::this_thread::sleep_for(50ms);return campus;},
                  [](const Campus&){std::this_thread::sleep_for(100ms);return Path(Internet::Unknown);},
                  Now, []{return false;}};
        Auth::RetryPolicy retry;
        const auto started = std::chrono::steady_clock::now();
        auto result = Observe(true,false,true,campus,retry,s,false,timing);
        Check(result.action == Action::Uncertain && !result.cancelled, "simulated timing run gives same decision");
        return std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now()-started).count();
    }
}

int main()
{
    Counts(); Wake(false); Wake(true); Recheck(false); Recheck(true); Cancel(); CancelPhysical();
    auto other = Teaching(); other.env.physicalNetworkSignature = "other-campus";
    Fallback(other,Internet::Online,0,Action::Healthy);
    auto dorm = Teaching(); dorm.portal = Portal::Dormitory; dorm.session = Session::Offline;
    Fallback(dorm,Internet::Online,1,Action::Authenticate);
    auto offline = Teaching(); offline.session = Session::Offline;
    Fallback(offline,Internet::Online,0,Action::Healthy);
    Fallback(offline,Internet::Unknown,1,Action::Authenticate);
    auto unknown = Teaching(); unknown.portal = Portal::None; unknown.session = Session::Unknown;
    Fallback(unknown,Internet::Unknown,0,Action::Waiting);
    auto serial = Sample(ProbeTiming::Serial), wake = Sample(ProbeTiming::WakeRefresh), recheck = Sample(ProbeTiming::Recheck);
    std::printf("PASS wake/recheck overlap, scoped requests, cancellation and portal decisions\n"
        "Synthetic delays only (default/portal/direct = 100/50/100 ms): serial=%lld ms, wake=%lld ms, recheck=%lld ms\n",
        serial, wake, recheck);
}
