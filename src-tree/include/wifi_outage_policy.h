#pragma once

#include "monitor_cycle.h"

namespace Monitor
{
    // Counts completed, fresh checks on one physical campus network. A healthy
    // proxy alone, an ambiguous redirect or a DNS failure cannot authorize a rejoin.
    class WifiOutage
    {
        Observation::Environment previous;
        long long first = 0, last = 0, nextAllowed = 0;
        unsigned count = 0;
        bool attempted = false;
    public:
        static constexpr long long cooldown = 1800;
        static bool Matches(const Cycle& cycle)
        {
            const auto& e = cycle.campus.env;
            return !cycle.cancelled && !cycle.current.cancelled && !cycle.direct.cancelled &&
                cycle.action == Action::Uncertain && cycle.campus.portal == Observation::Portal::Teaching &&
                cycle.campus.session == Observation::Session::Online &&
                !e.interfaceName.empty() && !e.localIp.empty() && !e.router.empty() && !e.linkLocalOnly &&
                cycle.current.state == Observation::Internet::Unknown &&
                cycle.direct.state == Observation::Internet::Unknown && !cycle.direct.campusIntercept &&
                cycle.direct.dnsFailures == 0;
        }
        void ResetSamples() { count = 0; }
        bool Observe(const Cycle& cycle, long long now)
        {
            if (!Matches(cycle)) { ResetSamples(); return false; }
            if (!count || !Observation::SamePhysicalNetwork(previous, cycle.campus.env) ||
                now < last || now - last > 60)
            {
                previous = cycle.campus.env;
                first = now;
                count = 0;
            }
            if (!count || last != now) count = std::min(count + 1, 3u);
            last = now;
            return count >= 3 && now - first >= 30 && !attempted && now >= nextAllowed;
        }
        void Defer(long long now) { ResetSamples(); nextAllowed = now + 120; }
        void Tried(long long now) { attempted = true; nextAllowed = now + cooldown; }
        // Only a verified campus connection ends the outage, not temporary
        // loss of association, cancellation, or a 204 received on a hotspot.
        void CampusOnline() { ResetSamples(); attempted = false; }
        bool Attempted() const { return attempted; }
        bool Watching(long long now) const { return count && !attempted && now >= nextAllowed; }
    };
}
