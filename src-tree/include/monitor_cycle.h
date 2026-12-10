#pragma once

#include "monitor_policy.h"
#include <functional>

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

    // The resident loop and fixtures share this observation/decision sequence.
    inline Cycle Observe(bool enabled, bool manual, bool refreshCampus,
        const Observation::Campus& cached, Auth::RetryPolicy& retry, const Sources& sources)
    {
        Cycle cycle;
        cycle.campus = cached;
        const auto stale = [&] { return sources.cancelled && sources.cancelled(); };
        if (!enabled && !manual) { cycle.action = Action::Paused; return cycle; }
        if (stale()) { cycle.cancelled = true; return cycle; }
        cycle.current = sources.current();
        if (stale() || cycle.current.cancelled) { cycle.cancelled = true; return cycle; }
        const bool online = cycle.current.state == Observation::Internet::Online;
        // Re-evaluate an outstanding dormitory login even when a tunnel still returns 204.
        // Only the new portal observation can authorize the next attempt.
        const bool checkPortal = manual || refreshCampus || !online || DormitoryOffline(cached);
        if (checkPortal) cycle.campus = sources.campus();
        if (stale()) { cycle.cancelled = true; return cycle; }
        if ((!online || DormitoryOffline(cycle.campus)) && cycle.campus.Confirmed() && !manual)
            cycle.direct = sources.direct(cycle.campus);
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
        cycle.action = Decide(enabled, manual, cycle.campus, cycle.current, cycle.direct, retry, sources.now());
        return cycle;
    }
}
