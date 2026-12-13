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
        long long wakeOpened = -1;
        unsigned count = 0;
        bool attempted = false, wakeNetworkKnown = false;
    public:
        static bool HasPhysicalRoute(const Observation::Environment& env)
        {
            return !env.interfaceName.empty() && !env.localIp.empty() && !env.router.empty() && !env.linkLocalOnly;
        }
        static constexpr long long cooldown = 1800;
        static constexpr long long wakeWindow = 60, wakeMinimum = 6;
        static bool Matches(const Cycle& cycle)
        {
            const auto& e = cycle.campus.env;
            return !cycle.cancelled && !cycle.current.cancelled && !cycle.direct.cancelled &&
                cycle.action == Action::Uncertain && cycle.campus.portal == Observation::Portal::Teaching &&
                cycle.campus.session == Observation::Session::Online &&
                HasPhysicalRoute(e) &&
                cycle.current.state == Observation::Internet::Unknown &&
                cycle.direct.state == Observation::Internet::Unknown && !cycle.direct.campusIntercept &&
                cycle.direct.dnsFailures == 0;
        }
        bool Confirm(const Cycle& fresh, const Observation::Environment& sampled,
                     bool quick, long long now) const
        {
            return Matches(fresh) && Observation::SamePhysicalNetwork(sampled, fresh.campus.env) &&
                (!quick || (InWakeWindow(now) && !fresh.current.campusIntercept && fresh.current.dnsFailures == 0));
        }
        void ResetSamples() { count = 0; }
        bool InWakeWindow(long long now) const
        {
            return wakeOpened >= 0 && now >= wakeOpened && now - wakeOpened < wakeWindow;
        }
        void OnWake(long long now)
        {
            // Repeated notifications for the same wake invalidate older checks
            // but cannot extend its window.
            if (!InWakeWindow(now)) { wakeOpened = now; wakeNetworkKnown = false; }
            ResetSamples();
        }
        void EndWakeWindow() { wakeOpened = -1; wakeNetworkKnown = false; ResetSamples(); }
        bool Observe(const Cycle& cycle, long long now)
        {
            // A still-working tunnel can return 204 before DHCP configures the
            // new physical interface. That alone says nothing about campus Wi-Fi.
            const bool earlyDefaultOnline = cycle.current.state == Observation::Internet::Online &&
                !cycle.campus.Confirmed() && !HasPhysicalRoute(cycle.campus.env);
            if (wakeOpened >= 0 && (!InWakeWindow(now) ||
                (cycle.action == Action::Healthy && !earlyDefaultOnline) || cycle.action == Action::NeedUser ||
                cycle.action == Action::Cooling || cycle.action == Action::PathProblem ||
                cycle.action == Action::Authenticate || cycle.action == Action::Paused ||
                (cycle.current.state != Observation::Internet::Unknown && !earlyDefaultOnline) ||
                cycle.direct.state != Observation::Internet::Unknown ||
                cycle.campus.portal == Observation::Portal::Dormitory ||
                cycle.campus.session == Observation::Session::Offline ||
                cycle.current.campusIntercept || cycle.current.dnsFailures ||
                cycle.direct.campusIntercept || cycle.direct.dnsFailures))
                EndWakeWindow();
            if (!Matches(cycle)) { ResetSamples(); return false; }
            if (wakeNetworkKnown && !Observation::SamePhysicalNetwork(previous, cycle.campus.env))
                EndWakeWindow();
            if (!count || !Observation::SamePhysicalNetwork(previous, cycle.campus.env) ||
                now < last || now - last > 60)
            {
                previous = cycle.campus.env;
                first = now;
                count = 0;
            }
            if (!count || last != now) count = std::min(count + 1, 3u);
            last = now;
            const bool fast = InWakeWindow(now);
            if (fast) wakeNetworkKnown = true;
            // A caller must obtain the auth lock and repeat the teaching portal
            // and dual-path checks before making any Wi-Fi request.
            return !attempted && now >= nextAllowed &&
                (fast ? count >= 2 && now - first >= wakeMinimum : count >= 3 && now - first >= 30);
        }
        void Defer(long long now) { EndWakeWindow(); nextAllowed = now + 120; }
        void Tried(long long now) { EndWakeWindow(); attempted = true; nextAllowed = now + cooldown; }
        // Only a verified campus connection ends the outage, not temporary
        // loss of association, cancellation, or a 204 received on a hotspot.
        void CampusOnline() { EndWakeWindow(); attempted = false; }
        bool Attempted() const { return attempted; }
        bool Watching(long long now) const { return count && !attempted && now >= nextAllowed; }
    };
}
