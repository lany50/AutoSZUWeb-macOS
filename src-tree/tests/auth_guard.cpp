#include "web.h"
#include "srun.h"
#include "status.h"
#include "app_ui.h"
#include <iostream>
#include <cstdlib>

namespace
{
    Observation::Environment environment;
    Observation::Campus nextObservation;
    Observation::InternetResult physicalCheck;
    int authCalls = 0, observationCalls = 0, physicalCalls = 0, logCalls = 0, failures = 0;
    std::string logged, receivedAcId;
    bool changeDuringDetection = false, changeDuringAuth = false;
    const std::string account = "TEST-ACCOUNT-DO-NOT-SEND";
    const std::string password = "TEST-PASSWORD-DO-NOT-SEND";
    void Check(bool ok, const char* text)
    { std::cout << (ok ? "PASS " : "FAIL ") << text << '\n'; if (!ok) ++failures; }
}
namespace Observation
{
    bool EnsureCurl() { return true; }
    Environment ReadEnvironment() { return environment; }
    Campus DetectCampus(const Environment&, const Operation::Cancelled&)
    {
        ++observationCalls;
        if (changeDuringDetection) environment.localIp = "192.0.2.99";
        return nextObservation;
    }
    InternetResult CheckInternet(const Environment* direct, int, bool, const Campus* campus,
        const Operation::Cancelled& cancelled)
    {
        ++physicalCalls;
        Check(direct && campus && direct->Key() == environment.Key() &&
              campus->portal == nextObservation.portal && !cancelled(),
              "fresh interception evidence uses the current physical interface and newly confirmed portal");
        return physicalCheck;
    }
    // Any accidental ePortal request in these isolated tests aborts before it can send.
    curl_slist* ConfigureDirect(CURL*, const Environment&, const std::string&, const std::string&)
    { std::abort(); }
}
bool IsFirstBoot() { return false; }
namespace AppUI
{
    bool ShouldShowAuthenticationResult() { return false; }
    Button ShowMessage(const std::string&,const std::string&,bool) { return Button::Ok; }
}
void WriteAuthLog(const std::string&, bool, const std::string&, const std::string& text)
{ ++logCalls; logged = text; }
bool SrunLogin(const std::string& user, const std::string& pass, std::string& message,
               Auth::Failure& failure, const Observation::Campus& campus, const Operation::Cancelled&)
{
    ++authCalls;
    receivedAcId = campus.acId;
    if (changeDuringAuth) environment.localIp = "192.0.2.99";
    message = "invalid credentials " + user + " " + pass;
    failure = Auth::Failure::Credentials;
    return false;
}
int main()
{
    environment.interfaceName = "en-test"; environment.localIp = "192.0.2.5"; environment.router = "192.0.2.1";
    Observation::Campus context; context.env = environment;
    auto result = Authenticate(account,password,context);
    Check(result.failure == Auth::Failure::NotCampus && authCalls == 0 && observationCalls == 0 && logCalls == 0,
        "unconfirmed network cannot transmit credentials or record an auth attempt");
    context.portal = Observation::Portal::Teaching;
    context.env.localIp = "192.0.2.6";
    result = Authenticate(account,password,context);
    Check(result.failure == Auth::Failure::NotCampus && authCalls == 0,
        "Wi-Fi change between detection and login prevents credential transmission");
    context.env = environment;
    nextObservation.env = environment;
    result = Authenticate(account,password,context);
    Check(result.failure == Auth::Failure::NotCampus && observationCalls == 1 && authCalls == 0,
        "stale campus evidence must be refreshed before login");
    nextObservation.portal = Observation::Portal::Teaching;
    result = Authenticate(account,password,context);
    Check(authCalls == 1 && result.failure == Auth::Failure::Credentials,
        "confirmed portal preserves typed authentication rejection");
    Check(logged.find(account) == std::string::npos && logged.find(password) == std::string::npos &&
        result.message.find(account) == std::string::npos && result.message.find(password) == std::string::npos,
        "server-echoed credentials are removed from logs and UI");
    Check(Status::Get().authCount == 1, "only the actual authentication invocation is counted");
    nextObservation.portal = Observation::Portal::Dormitory;
    nextObservation.session = Observation::Session::Offline;
    for (bool manual : {false, true})
    {
        result = Authenticate(account,password,context,{},manual);
        Check(result.failure == Auth::Failure::SessionChanged && authCalls == 1 && logCalls == 1,
              "changing the portal during the last check cannot switch the destination for a login");
    }
    nextObservation.portal = Observation::Portal::Teaching;
    nextObservation.session = Observation::Session::Online;
    result = Authenticate(account,password,context,{},false);
    Check(result.alreadyOnline && !result.ok && authCalls == 1 && logCalls == 1,
        "session restored during portal refresh skips automatic credential submission");
    nextObservation.session = Observation::Session::Unknown;
    context.session = Observation::Session::Offline;
    result = Authenticate(account,password,context,{},false);
    Check(result.failure == Auth::Failure::SessionChanged && authCalls == 1 && logCalls == 1,
        "an earlier offline session does not authorize automatic login after its evidence disappears");
    physicalCheck.state = Observation::Internet::Online;
    result = Authenticate(account,password,context,{},false);
    Check(result.alreadyOnline && authCalls == 1 && logCalls == 1,
        "a restored physical path does not need another automatic login");
    physicalCheck = {};
    result = Authenticate(account,password,context,[] { return true; });
    Check(result.failure == Auth::Failure::Cancelled && authCalls == 1,
        "cancelled configuration prevents authentication before portal detection");
    changeDuringDetection = true;
    result = Authenticate(account,password,context);
    Check(result.failure == Auth::Failure::Cancelled && authCalls == 1 && logCalls == 1,
        "network change during portal detection prevents credential submission");
    changeDuringDetection = false; environment = context.env;
    changeDuringAuth = true;
    result = Authenticate(account,password,context);
    Check(result.failure == Auth::Failure::Cancelled && logCalls == 1 && Status::Get().authCount == 1,
        "response from an obsolete network cannot publish authentication state");
    changeDuringAuth = false; environment = context.env;
    physicalCheck.state = Observation::Internet::Captive; physicalCheck.campusIntercept = true;
    physicalCheck.acId = "19";
    context.acId = "12";
    nextObservation.acId.clear();
    result = Authenticate(account,password,context,{},false);
    Check(result.failure == Auth::Failure::Credentials && Status::Get().authCount == 2 && receivedAcId == "19",
        "fresh physical interception still permits authentication on the same portal and forwards captured ac_id");
    context.session = Observation::Session::Offline;
    nextObservation.session = Observation::Session::Offline;
    nextObservation.acId.clear();
    context.acId = "16";
    result = Authenticate(account,password,context,{},false);
    Check(receivedAcId == "16",
        "pre-submit portal refresh preserves earlier captured ac_id on the same physical network");
    nextObservation.session = Observation::Session::Online;
    const int attemptsBeforeManual = authCalls;
    const int logsBeforeManual = logCalls;
    for (const auto state : {Observation::Internet::Online, Observation::Internet::Unknown,
                             Observation::Internet::Captive})
    {
        physicalCheck = {};
        physicalCheck.state = state;
        const int previous = physicalCalls;
        result = Authenticate(account,password,context,{},true);
        Check(result.alreadyOnline && !result.ok && physicalCalls == previous + 1 &&
              authCalls == attemptsBeforeManual && logCalls == logsBeforeManual,
              "manual repair checks the online session's physical path without re-sending credentials on an untrusted redirect, timeout or 204");
    }
    physicalCheck = {};
    physicalCheck.cancelled = true;
    result = Authenticate(account,password,context,{},true);
    Check(result.failure == Auth::Failure::Cancelled && authCalls == attemptsBeforeManual,
          "a cancelled physical recheck never submits a manual login");
    physicalCheck = {};
    physicalCheck.state = Observation::Internet::Captive;
    physicalCheck.campusIntercept = true;
    physicalCheck.acId = "21";
    result = Authenticate(account,password,context,{},true);
    Check(result.failure == Auth::Failure::Credentials && authCalls == attemptsBeforeManual + 1 && receivedAcId == "21",
          "manual recovery accepts a newly verified physical interception by the same portal despite stale online status");
    return failures ? 1 : 0;
}
