#import <AppKit/AppKit.h>
#include <SystemConfiguration/SystemConfiguration.h>
#include <SystemConfiguration/CaptiveNetwork.h>
#include "wake_signal.h"
#include "network_observation.h"
#include "verified_auth.h"
#include <filesystem>
#include <fstream>
#include <iostream>
#include <unistd.h>
namespace fs=std::filesystem;
static fs::path directory;
fs::path GetConfigPath(){return directory/"setting.json";}
// Isolate the captive portal checks from the actual Wi-Fi and system websheet.
static Observation::Campus fixture;
static Observation::Internet directState = Observation::Internet::Unknown;
static int portalReads = 0, directChecks = 0, reports = 0;
static bool waitingOnUI = false, closeDuringProbe = false;
Observation::Environment Observation::ReadEnvironment() { return fixture.env; }
Observation::Campus Observation::DetectCampus(const Environment&, const Operation::Cancelled&)
{
    ++portalReads;
    return fixture;
}
Observation::InternetResult Observation::CheckInternet(const Environment* env, int, bool,
    const Campus*, const Operation::Cancelled&)
{
    ++directChecks;
    if (closeDuringProbe) waitingOnUI = false;
    InternetResult result;
    if (env && env->interfaceName == "en0") result.state = directState;
    return result;
}
extern "C" CFPropertyListRef SCDynamicStoreCopyValue(SCDynamicStoreRef, CFStringRef key)
{
    if (!CFEqual(key, CFSTR("State:/Network/Interface/en0/CaptiveNetwork"))) return nullptr;
    return CFRetain((CFDictionaryRef)@{@"WaitingOnUI": @(waitingOnUI)});
}
extern "C" Boolean CNMarkPortalOnline(CFStringRef name)
{
    if (!CFEqual(name, CFSTR("en0"))) return false;
    ++reports;
    return true;
}

static bool TestCaptivePrompt()
{
    const uint64_t generation = WakeSignal::Generation();
    const uint64_t control = WakeSignal::ControlGeneration();
    NSDictionary* waiting = @{@"Stage": @"Unknown", @"WaitingOnUI": @YES};
    NSDictionary* idle = @{@"Stage": @"Unknown", @"WaitingOnUI": @NO};
    const auto changed = [](const char* name, id state) {
        if (NativeEvents::NewCaptivePrompt(name, (CFPropertyListRef)state, "en0"))
            WakeSignal::Notify(WakeSignal::CaptivePrompt);
        return WakeSignal::Take();
    };
    const bool ignoresUnrelated =
        changed("en1", waiting) == WakeSignal::None &&
        changed("en0", idle) == WakeSignal::None &&
        changed("en0", @{@"WaitingOnUI": @"true"}) == WakeSignal::None &&
        changed("en0", @{@"Stage": @"Unknown"}) == WakeSignal::None;
    const bool edgeTriggered =
        changed("en0", waiting) == WakeSignal::CaptivePrompt &&
        changed("en0", waiting) == WakeSignal::None &&
        changed("en1", nil) == WakeSignal::None &&
        changed("en0", waiting) == WakeSignal::None &&
        changed("en0", nil) == WakeSignal::None &&
        changed("en0", waiting) == WakeSignal::CaptivePrompt &&
        changed("en0", idle) == WakeSignal::None &&
        changed("en0", waiting) == WakeSignal::CaptivePrompt;
    const bool didNotCancel = WakeSignal::Generation() == generation &&
        WakeSignal::ControlGeneration() == control;
    std::cout << (ignoresUnrelated ? "PASS " : "FAIL ") << "ignore inactive interfaces and ordinary captive state\n"
              << (edgeTriggered ? "PASS " : "FAIL ") << "recheck once per system captive prompt on the monitored interface\n"
              << (didNotCancel ? "PASS " : "FAIL ") << "system captive prompt preserves in-flight operations\n";
    return ignoresUnrelated && edgeTriggered && didNotCancel;
}
static bool TestPortalRecovery()
{
    NativeEvents::NewCaptivePrompt("en0", nullptr, "en0");
    NativeEvents::NewCaptivePrompt("en0", (CFDictionaryRef)@{@"WaitingOnUI": @YES}, "en0");
    fixture.portal = Observation::Portal::Dormitory;
    fixture.session = Observation::Session::Online;
    fixture.env.interfaceName = "en0";
    fixture.env.localIp = "192.0.2.2";
    fixture.env.router = "192.0.2.1";
    fixture.env.physicalNetworkSignature = "campus-1";
    const auto campus = fixture;
    Auth::Verified verified;
    verified.auth.ok = true;
    verified.current.state = Observation::Internet::Online;
    const auto attempt = [&](const Operation::Cancelled& stale = [] { return false; }) {
        return NativeEvents::ReportPortalRecovery(campus, verified, stale);
    };
    const bool noWindow = !attempt() && !portalReads && !directChecks;
    waitingOnUI = true;
    verified.auth.ok = false;
    const bool noAuth = !attempt() && !portalReads;
    verified.auth.ok = true;
    fixture.env.physicalNetworkSignature = "campus-2";
    const bool changed = !attempt() && !portalReads;
    fixture = campus;
    fixture.portal = Observation::Portal::Teaching;
    const bool otherPortal = !attempt() && !directChecks;
    fixture = campus;
    fixture.session = Observation::Session::Offline;
    const bool offline = !attempt() && !directChecks;
    fixture.session = Observation::Session::Unknown;
    verified.auth.ok = false;
    verified.auth.alreadyOnline = true;
    const bool unconfirmed = !attempt() && !directChecks;
    fixture = campus;
    const bool defaultOnly = !attempt() && directChecks == 1 && !reports;
    directState = Observation::Internet::Online;
    closeDuringProbe = true;
    const bool closed = !attempt() && !reports;
    closeDuringProbe = false;
    waitingOnUI = true;
    const int before = directChecks;
    const bool cancelled = !attempt([&] { return directChecks > before; }) && !reports;
    verified.direct.state = Observation::Internet::Online;
    const int verifiedChecks = directChecks;
    const bool once = attempt() && !attempt() && reports == 1 && directChecks == verifiedChecks;
    NativeEvents::NewCaptivePrompt("en0", nullptr, "en0");
    NativeEvents::NewCaptivePrompt("en0", (CFDictionaryRef)@{@"WaitingOnUI": @YES}, "en0");
    verified.auth.ok = true;
    verified.auth.alreadyOnline = false;
    const bool next = attempt() && reports == 2;
    Observation::InternetResult current, direct;
    current.state = Observation::Internet::Online;
    const auto healthy = [&] {
        return NativeEvents::ReportOnlineSession(campus, current, direct, [] { return false; });
    };
    const int priorReads = portalReads;
    const bool previousReport = !healthy() && portalReads == priorReads;
    NativeEvents::NewCaptivePrompt("en0", nullptr, "en0");
    waitingOnUI = false;
    const bool ordinary = !healthy() && portalReads == priorReads && directChecks == verifiedChecks;
    waitingOnUI = true;
    NativeEvents::NewCaptivePrompt("en0", (CFDictionaryRef)@{@"WaitingOnUI": @YES}, "en0");
    fixture.session = Observation::Session::Unknown;
    const bool staleSession = !healthy() && directChecks == verifiedChecks;
    fixture = campus;
    directState = Observation::Internet::Captive;
    const bool captive = !healthy() && reports == 2;
    directState = Observation::Internet::Online;
    const bool existing = healthy() && !healthy() && !attempt() && reports == 3;
    const bool healthyHandling = previousReport && ordinary && staleSession && captive && existing;
    const bool guarded = noWindow && noAuth && changed && otherPortal && offline && unconfirmed && defaultOnly;
    std::cout << (guarded ? "PASS " : "FAIL ") << "online advisory requires a waiting sheet, campus auth and physical 204\n"
              << (closed && cancelled ? "PASS " : "FAIL ") << "closed websheet and stale verification suppress the advisory\n"
              << (once && next ? "PASS " : "FAIL ") << "one advisory per verified prompt for the matching physical interface\n"
              << (healthyHandling ? "PASS " : "FAIL ") << "healthy observations confirm existing sessions and recheck direct internet only for a pending sheet\n";
    return guarded && closed && cancelled && once && next && healthyHandling;
}
int main()
{
    @autoreleasepool
    {
        directory=fs::temp_directory_path()/("AutoSZUEvents-"+std::to_string(getpid()));fs::create_directories(directory);
        {std::ofstream file(GetConfigPath());file<<"{}";}
        WakeSignal::Take();
        const bool captive = TestCaptivePrompt();
        const bool recovery = TestPortalRecovery();
        const bool native=NativeEvents::Start();
        {std::ofstream file(directory/"new.json");file<<"{\"AutoAuth\":false}";}
        fs::rename(directory/"new.json",GetConfigPath());
        bool received=false;
        for(int i=0;i<40 && !received;++i)
        {
            [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:.05]];
            received = (WakeSignal::Take() & WakeSignal::Settings) != 0;
        }
        std::cout << (native ? "PASS " : "FAIL ") << "native network and config event observers start\n";
        std::cout << (received ? "PASS " : "FAIL ") << "atomic config replacement wakes monitor without polling\n";
        fs::remove_all(directory);return native&&received&&captive&&recovery?0:1;
    }
}
