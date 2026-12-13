#include "wifi_rejoin_followup.h"
#include <cstdlib>
#include <iostream>

using Followup = Monitor::WifiRejoinFollowup;
using Phase = Followup::Phase;
using Link = WiFiRecovery::Detail::Link;

static void check(bool ok, const char* name)
{
    if (!ok) { std::cerr << "failed: " << name << '\n'; std::exit(1); }
}

int main()
{
    using namespace Observation;
    Campus campus;
    campus.portal = Portal::Teaching; campus.session = Session::Online;
    InternetResult online, unknown; online.state = Internet::Online;
    check(Monitor::VerifiedRejoin(campus, online, online), "fresh teaching session and both paths verified");
    check(!Monitor::VerifiedRejoin(campus, online, unknown) && !Monitor::VerifiedRejoin(campus, unknown, online),
          "one good route cannot complete recovery");
    auto cancelled = online; cancelled.cancelled = true;
    check(!Monitor::VerifiedRejoin(campus, online, cancelled) && !Monitor::VerifiedRejoin(campus, cancelled, online),
          "interrupted probes cannot complete recovery");
    campus.session = Session::Unknown;
    check(!Monitor::VerifiedRejoin(campus, online, online), "unverified session");
    campus.portal = Portal::None; campus.session = Session::Online;
    check(!Monitor::VerifiedRejoin(campus, online, online), "hotspot cannot complete recovery");
    Followup followup;
    check(!followup.Active() && followup.Observe(75, Link::Original, true) == Phase::Idle,
          "no follow-up without an accepted rejoin");

    followup.Start(100);
    check(followup.Observe(101, Link::Detached, true) == Phase::WaitForLink &&
          followup.Observe(102, Link::OtherOrUnknown, true) == Phase::WaitForLink &&
          followup.Observe(103, Link::Settling, true) == Phase::WaitForLink,
          "a stale address on a detached or unidentified link does not authorize a probe");
    check(followup.Observe(104, Link::Original, false) == Phase::WaitForAddress &&
          followup.Observe(113, Link::Original, false) == Phase::WaitForAddress,
          "an association can precede the new DHCP address and router");
    check(followup.Observe(114, Link::Original, true) == Phase::VerifyPaths && followup.Active(),
          "a valid physical route only authorizes verification");
    check(followup.Observe(115, Link::Original, false) == Phase::WaitForAddress,
          "address loss during verification revokes permission to publish success");
    followup.Stop();
    check(followup.Observe(116, Link::Original, true) == Phase::Idle,
          "completed or cancelled follow-up stays closed");

    for (const auto left : {Link::Other, Link::PowerOff})
    {
        followup.Start(200);
        check(followup.Observe(201, Link::Original, true) == Phase::VerifyPaths &&
              followup.Observe(202, left, true) == Phase::LeftNetwork && !followup.Active(),
              "a different Wi-Fi or disabled radio cancels pending verification");
        check(followup.Observe(203, Link::Original, true) == Phase::Idle,
              "returning from a hotspot cannot complete the earlier attempt");
    }

    followup.Start(300);
    check(followup.Observe(344, Link::Original, true) == Phase::VerifyPaths &&
          followup.Observe(345, Link::Original, true) == Phase::TimedOut &&
          followup.Observe(346, Link::Original, true) == Phase::Idle,
          "the window does not extend during association, DHCP or in-flight probes");
    followup.Start(400);
    check(followup.Observe(399, Link::Original, true) == Phase::TimedOut && !followup.Active(),
          "clock rollback cannot silently extend a pending attempt");
    std::cout << "Wi-Fi rejoin follow-up checks passed (offline fixtures)\n";
}
