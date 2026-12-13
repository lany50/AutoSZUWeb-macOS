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

    WifiOutage wake;
    check(!wake.Observe(outage, 85) && !wake.Observe(outage, 98), "ordinary failures before wake");
    wake.OnWake(100);
    check(wake.InWakeWindow(100) && !wake.Watching(100) &&
          !wake.Observe(outage, 101) && wake.Watching(101) && !wake.Observe(outage, 101) &&
          !wake.Observe(outage, 106) && wake.Observe(outage, 107),
          "post-wake route: distinct failures span at least six seconds, excluding earlier samples");
    check(wake.Confirm(outage, env, true, 108) && !wake.Confirm(changed, env, true, 108) &&
          !wake.Confirm(outage, env, true, 160), "locked confirmation requires the original physical link and fresh wake evidence");
    auto bad = outage; bad.current.dnsFailures = 1;
    check(!wake.Confirm(bad, env, true, 108), "a new default-route DNS fault vetoes the faster rejoin inside the lock");
    bad.current.dnsFailures = 0; bad.current.campusIntercept = true;
    check(!wake.Confirm(bad, env, true, 108), "new redirection inside the lock also vetoes the fast request");
    bad = outage; bad.direct.state = Internet::Online;
    check(!wake.Confirm(bad, env, true, 108), "spontaneous reconnection before commit avoids a disassociation");
    WifiOutage normal;
    check(!normal.Observe(outage, 101) && !normal.Observe(outage, 107) &&
          !normal.Observe(outage, 130) && normal.Observe(outage, 131),
          "identical outage without a wake still requires thirty seconds");
    WifiOutage edge;
    edge.OnWake(100); edge.Observe(outage, 153); edge.OnWake(158);
    check(!edge.Observe(outage, 159) && !edge.InWakeWindow(160) &&
          !edge.Observe(outage, 160) && !edge.Observe(outage, 166) &&
          !edge.Observe(outage, 189) && edge.Observe(outage, 190),
          "repeat wake cannot extend the minute or carry accelerated samples into the ordinary path");
    WifiOutage moved;
    moved.OnWake(100); moved.Observe(outage, 101); moved.ResetSamples();
    check(!moved.Observe(changed, 108) && !moved.InWakeWindow(108) &&
          !moved.Observe(changed, 115) && moved.Observe(changed, 138),
          "a different physical network after a change notification gets the ordinary threshold");
    WifiOutage address;
    address.OnWake(0);
    auto noLease = Cycle{};
    check(!address.Observe(noLease, 1) && address.InWakeWindow(1) &&
          !address.Observe(outage, 9) && address.Observe(outage, 15),
          "waiting for DHCP is not a failure sample and does not consume the opportunity");
    noLease.action = Action::Healthy;
    noLease.current.state = Internet::Online;
    WifiOutage delayed;
    delayed.OnWake(0);
    check(!delayed.Observe(noLease, 1) && !delayed.Watching(1) && delayed.InWakeWindow(1),
          "default 204 before DHCP and portal identification is neither recovery nor a failed sample");
    noLease.campus.env = outage.campus.env;
    noLease.campus.env.router.clear();
    check(!delayed.Observe(noLease, 2) && delayed.InWakeWindow(2) && !delayed.Watching(2) &&
          !delayed.Observe(outage, 9) && delayed.Observe(outage, 15),
          "an address without a router is still in transition; only subsequent real failures count");
    noLease.campus.env = outage.campus.env;
    WifiOutage hotspot; hotspot.OnWake(20);
    check(!hotspot.Observe(noLease, 21) && !hotspot.InWakeWindow(21) && !hotspot.Watching(21),
          "working default path on an addressed non-campus network ends the wake window");
    for (unsigned i = 0; i < 10; ++i) {
        WifiOutage interrupted; interrupted.OnWake(100); interrupted.Observe(outage, 101);
        auto event = outage;
        switch (i) {
            case 0: event.action = Action::Healthy; break;
            case 1: event.direct.dnsFailures = 1; break;
            case 2: event.direct.campusIntercept = true; break;
            case 3: event.action = Action::Cooling; break;
            case 4: event.action = Action::NeedUser; break;
            case 5: event.campus.session = Session::Offline; break;
            case 6: event.current.state = Internet::Online; break;
            case 7: event.current.state = Internet::Captive; break;
            case 8: event.current.campusIntercept = true; break;
            case 9: event.current.dnsFailures = 1; break;
        }
        check(!interrupted.Observe(event, 104) && !interrupted.InWakeWindow(104) &&
              !interrupted.Observe(outage, 112) && !interrupted.Observe(outage, 118),
              "healthy paths, DNS, captive, login and account/cooldown outcomes cancel acceleration");
    }
    WifiOutage veto;
    veto.OnWake(200); veto.Observe(outage, 201); veto.EndWakeWindow();
    check(!veto.InWakeWindow(202) && !veto.Observe(outage, 208),
          "settings changes and manual checks can cancel the fast path");
    veto.OnWake(220); veto.Observe(outage, 221); veto.Tried(228); veto.OnWake(229);
    check(!veto.Observe(outage, 230) && !veto.Observe(outage, 237) && !veto.Watching(237),
          "another wake cannot repeat the request");
    veto.CampusOnline(); veto.OnWake(238);
    check(!veto.Observe(outage, 239) && !veto.Observe(outage, 247) && !veto.Watching(247),
          "a new verified outage still honors the existing cooldown");
}
