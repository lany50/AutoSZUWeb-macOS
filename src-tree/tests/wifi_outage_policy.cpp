#include "wifi_outage_policy.h"
#include <cstdio>
#include <cstdlib>

using namespace Observation;
using namespace Monitor;
static void check(bool ok, const char* detail)
{
    std::printf("%s %s\n", ok ? "PASS" : "FAIL", detail);
    if (!ok) std::exit(1);
}
int main()
{
    Cycle outage;
    outage.action = Action::Uncertain;
    outage.campus.portal = Portal::Teaching; outage.campus.session = Session::Online;
    auto& env = outage.campus.env;
    env.interfaceName = "en-test"; env.localIp = "192.0.2.10"; env.router = "192.0.2.1";
    env.physicalNetworkSignature = "campus";
    for (int i = 0; i < 12; ++i)
    {
        auto c = outage;
        switch(i) {
            case 0: c.campus.portal = Portal::Dormitory; break;
            case 1: c.campus.portal = Portal::None; break;
            case 2: c.campus.session = Session::Offline; break;
            case 3: c.campus.session = Session::Unknown; break;
            case 4: c.direct.state = Internet::Online; break;
            case 5: c.current.state = Internet::Online; break;
            case 6: c.direct.campusIntercept = true; break;
            case 7: c.direct.dnsFailures = 1; break;
            case 8: c.cancelled = true; break;
            case 9: c.campus.env.linkLocalOnly = true; break;
            case 10: c.action = Action::Cooling; break;
            case 11: c.direct.state = Internet::Captive; break;
        }
        check(!WifiOutage::Matches(c), "other network, inconclusive or changing conditions cannot rejoin");
    }
    WifiOutage p;
    check(!p.Observe(outage, 0) && !p.Observe(outage, 10) && !p.Observe(outage, 20), "short disruption is ignored");
    auto changed = outage; changed.campus.env.physicalNetworkSignature = "different";
    check(!p.Observe(changed, 35) && !p.Observe(outage, 45), "network change discards preceding failures");
    check(!p.Observe(outage, 150) && !p.Observe(outage, 180), "sleep gap and two samples alone are insufficient");
    check(p.Observe(outage, 190), "persistent dual-path outage qualifies after three checks spanning thirty seconds");
    p.Tried(190);
    p.ResetSamples();
    check(!p.Observe(outage, 1990) && !p.Observe(outage, 2005) && !p.Observe(outage, 2020),
          "same outage cannot repeat the rejoin even after cooldown or network events");
    p.CampusOnline();
    check(!p.Observe(outage, 2021) && !p.Observe(outage, 2030) && p.Observe(outage, 2051), "verified campus recovery rearms after cooldown");
    p.Tried(2051); p.CampusOnline();
    check(!p.Observe(outage, 2061) && !p.Observe(outage, 2071) && !p.Observe(outage, 2101), "short-lived recovery does not bypass cooldown");
}
