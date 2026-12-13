#pragma once

#include "monitor_policy.h"
#include <functional>
#include <future>

namespace Monitor
{
    struct Sources
    {
        std::function<Observation::InternetResult()> current;
        std::function<Observation::Campus()> campus;
        std::function<Observation::InternetResult(const Observation::Campus&)> direct;
        std::function<long long()> now;
        Operation::Cancelled cancelled;
    };

    struct Cycle
    {
        Observation::Campus campus;
        Observation::InternetResult current;
        Observation::InternetResult direct;
        Action action = Action::Waiting;
        bool cancelled = false;
    };

    // Both parallel modes require a fresh portal observation that was already due.
    // Only an outage recheck can start a physical probe before the default result.
    enum class ProbeTiming { Serial, WakeRefresh, Recheck };

    // The resident loop and fixtures share this observation/decision sequence.
    inline Cycle Observe(bool enabled, bool manual, bool refreshCampus,
        const Observation::Campus& cached, Auth::RetryPolicy& retry, const Sources& sources,
        bool teachingOutage = false, ProbeTiming timing = ProbeTiming::Serial)
    {
        Cycle cycle;
        cycle.campus = cached;
        const auto stale = [&] { return sources.cancelled && sources.cancelled(); };
        if (!enabled && !manual) { cycle.action = Action::Paused; return cycle; }
        if (stale()) { cycle.cancelled = true; return cycle; }
        const bool parallel = !manual && refreshCampus && timing != ProbeTiming::Serial;
        bool prefetched = false;
        Observation::InternetResult physical;
        if (parallel)
        {
            auto current = std::async(std::launch::async, [&] { return sources.current(); });
            cycle.campus = sources.campus();
            if (!stale() && timing == ProbeTiming::Recheck &&
                cached.portal == Observation::Portal::Teaching && cached.session == Observation::Session::Online &&
                cycle.campus.portal == Observation::Portal::Teaching && cycle.campus.session == Observation::Session::Online &&
                Observation::SamePhysicalNetwork(cached.env, cycle.campus.env) &&
                current.wait_for(std::chrono::seconds(0)) != std::future_status::ready)
            {
                // Use fresh identity for trusted redirects. Do not commit the physical
                // result if the ordinary decision only calls for a default-route check.
                physical = sources.direct(cycle.campus);
                prefetched = true;
            }
            cycle.current = current.get();
        }
        else cycle.current = sources.current();
        if (stale() || cycle.current.cancelled || (prefetched && physical.cancelled))
        { cycle.cancelled = true; return cycle; }
        const bool online = cycle.current.state == Observation::Internet::Online;
        // A previous dormitory sign-in page cannot authorize a new login by itself.
        const bool checkPortal = manual || refreshCampus || !online || DormitoryOffline(cached) ||
            (teachingOutage && cached.portal == Observation::Portal::Teaching);
        if (checkPortal && !parallel) cycle.campus = sources.campus();
        if (stale()) { cycle.cancelled = true; return cycle; }
        const bool requireDirect = teachingOutage && cycle.campus.portal == Observation::Portal::Teaching;
        if ((!online || requireDirect || DormitoryOffline(cycle.campus)) && cycle.campus.Confirmed() && !manual)
            cycle.direct = prefetched ? physical : sources.direct(cycle.campus);
        if (stale() || cycle.direct.cancelled) { cycle.cancelled = true; return cycle; }
        if (cycle.campus.portal == Observation::Portal::Teaching && cycle.direct.campusIntercept)
        {
            if (cycle.campus.acId.empty() && !cycle.direct.acId.empty())
                cycle.campus.acId = cycle.direct.acId;
            if (cycle.campus.redirectUrl.empty() && !cycle.direct.redirectUrl.empty())
                cycle.campus.redirectUrl = cycle.direct.redirectUrl;
        }
        // The SRun access-controller error is specific to the teaching portal.
        // Its block or delayed direct retry no longer applies to a newly identified dormitory portal.
        if (checkPortal && cycle.campus.portal == Observation::Portal::Dormitory &&
            retry.failure == Auth::Failure::UnknownAcType)
            retry.Reset();
        cycle.action = Decide(enabled, manual, cycle.campus, cycle.current, cycle.direct, retry, sources.now(), requireDirect);
        return cycle;
    }
}
