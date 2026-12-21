#include "wifi_recovery.h"
#include <cstdlib>
#include <iostream>
namespace
{
    using L = WiFiRecovery::Detail::Link;
    using R = WiFiRecovery::Result;
    struct Fake
    {
        bool ready = true, same = true, saved = true, ok = true, fallback = false;
        L current = L::Original, afterDetach = L::Detached, afterJoin = L::Detached;
        int detaches = 0, joins = 0, restores = 0, waits = 0;
        L afterWait = L::Detached;
        bool prepare() const { return ready; }
        bool samePhysical() const { return same; }
        bool stillSaved() const { return saved; }
        L link() const { return current; }
        void waitBriefly() { ++waits; current = afterWait; }
        void detach() { ++detaches; current = afterDetach; }
        bool join() { ++joins; current = afterJoin; return ok; }
        bool restore() { ++restores; return fallback; }
    };
    void check(bool yes, const char* name) {
        if (!yes) { std::cerr << "failed: " << name << '\n'; std::exit(1); }
    }
}
int main()
{
    using WiFiRecovery::Detail::Perform;
    Fake missing; missing.ready = false;
    check(Perform(missing,{}) == R::Unavailable && !missing.detaches, "unprepared original profile");
    Fake stale; stale.same = false;
    check(Perform(stale,{}) == R::Changed && !stale.detaches, "stale physical identity");
    Fake veto; int n = 0;
    check(Perform(veto,[&]{return ++n == 2;}) == R::Changed && !veto.detaches, "cancel at commit");
    Fake self;
    check(Perform(self,[&]{return self.detaches != 0;}) == R::Requested && self.joins == 1,
          "self-induced generation change still restores original network");
    for (auto other : { L::OtherOrUnknown, L::PowerOff })
    {
        Fake switched; switched.afterDetach = other;
        check(Perform(switched,{}) == R::Changed && !switched.joins && !switched.restores,
              "manual network choice or radio off wins after detach");
        Fake later; later.ok = false; later.afterJoin = other;
        check(Perform(later,{}) == R::Changed && !later.restores, "never replace later user choice");
    }
    Fake settle; settle.afterDetach=L::Settling;
    check(Perform(settle,{}) == R::Requested && settle.waits==1 && settle.joins==1,
          "transient missing station metadata clears before directed join");
    Fake unresolved; unresolved.afterDetach=L::Settling; unresolved.afterWait=L::Settling;
    check(Perform(unresolved,{}) == R::Changed && unresolved.waits==10 && !unresolved.joins,
          "ambiguous transition is bounded and never overrides unknown network");
    Fake leave; leave.afterDetach=L::Settling; leave.afterWait=L::OtherOrUnknown;
    check(Perform(leave,{}) == R::Changed && !leave.joins, "switch during transition wins");
    Fake forgotten; forgotten.saved = false;
    check(Perform(forgotten,{}) != R::Requested && !forgotten.joins && !forgotten.restores,
          "never re-add forgotten network");
    Fake autoJoined; autoJoined.ok = false; autoJoined.afterJoin = L::Original;
    check(Perform(autoJoined,{}) == R::Requested && !autoJoined.restores, "OS already rejoined");
    Fake retry; retry.ok = false; retry.fallback = true;
    check(Perform(retry,{}) == R::Requested && retry.restores == 1 && retry.detaches == 1,
          "one recovery request after failed join");
    Fake failed; failed.ok = false;
    check(Perform(failed,{}) == R::Failed && failed.restores == 1 && failed.detaches == 1,
          "both join attempts failed without a loop");
    using WiFiRecovery::Detail::SavedSSIDInPreferredList;
    check(SavedSSIDInPreferredList("Preferred networks on en0:\n\tSZU_WLAN\n\tOther\n", "SZU_WLAN"),
          "exact tab-indented saved SSID matches");
    check(SavedSSIDInPreferredList("Preferred networks on en0:\r\n\tOther\r\n\tSZU_WLAN\r\n", "SZU_WLAN"),
          "CRLF preferred list matches exact SSID");
    check(!SavedSSIDInPreferredList("Preferred networks on en0 (SZU_WLAN):\n\tOther\n", "SZU_WLAN"),
          "header line is ignored");
    check(!SavedSSIDInPreferredList("Preferred networks on en0:\n\tSZU_WLAN_5G\n\tSZU_WLAN \n", "SZU_WLAN"),
          "prefix or trailing-space SSID never false-matches");
    check(!SavedSSIDInPreferredList("", "SZU_WLAN"), "empty preferred list returns false");
    std::cout << "Wi-Fi reassociation decisions passed (synthetic backend only)\n";
}
