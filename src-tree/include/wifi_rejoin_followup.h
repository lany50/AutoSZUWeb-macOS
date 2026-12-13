#pragma once

#include "wifi_recovery.h"

namespace Monitor
{
    inline bool VerifiedRejoin(const Observation::Campus& campus,
                               const Observation::InternetResult& current,
                               const Observation::InternetResult& direct)
    {
        return campus.portal == Observation::Portal::Teaching && campus.session == Observation::Session::Online &&
            !current.cancelled && !direct.cancelled &&
            current.state == Observation::Internet::Online && direct.state == Observation::Internet::Online;
    }

    // Read-only follow-up to one accepted request to rejoin the saved campus SSID.
    // A DHCP lease may arrive well after association, and may contain a different IP.
    class WifiRejoinFollowup
    {
        bool active = false;
        long long started = 0;

    public:
        enum class Phase { Idle, WaitForLink, WaitForAddress, VerifyPaths, LeftNetwork, TimedOut };
        static constexpr long long windowSeconds = 45;

        void Start(long long now) { started = now; active = true; }
        bool Active() const { return active; }
        void Stop() { active = false; }

        // 'usable' must describe the original Wi-Fi interface (IPv4 and router),
        // not a tunnel, Ethernet or a stale address from before the detach.
        // VerifyPaths only permits probes. Check this again after probing and
        // confirm a fresh teaching portal and both paths before reporting recovery.
        Phase Observe(long long now, WiFiRecovery::Detail::Link link, bool usable)
        {
            using Link = WiFiRecovery::Detail::Link;
            if (!active) return Phase::Idle;
            if (link == Link::PowerOff || link == Link::Other)
            {
                Stop();
                return Phase::LeftNetwork;
            }
            if (now < started || now - started >= windowSeconds)
            {
                Stop();
                return Phase::TimedOut;
            }
            if (link != Link::Original) return Phase::WaitForLink;
            return usable ? Phase::VerifyPaths : Phase::WaitForAddress;
        }
    };
}
