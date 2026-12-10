#include "campus_hint.h"
#include "json_store.h"

#include <cstdio>
#include <sys/stat.h>
#include <unistd.h>

namespace
{
    int failures = 0;
    void Check(bool ok, const char* description)
    {
        std::printf("%s %s\n", ok ? "PASS" : "FAIL", description);
        if (!ok) ++failures;
    }
}

int main()
{
    char path[] = "/tmp/autoszu-campus-hint-XXXXXX";
    if (!mkdtemp(path)) return 2;
    const std::filesystem::path dir = path, file = dir / "campus-hint.json";
    Observation::Environment env;
    env.interfaceName = "en0"; env.localIp = "192.0.2.2"; env.router = "192.0.2.1";
    env.dnsServers = {"192.0.2.53"}; env.physicalNetworkSignature = "00112233";
    Observation::Campus campus;
    campus.env = env;
    Observation::CampusHint hint(dir);
    constexpr std::time_t now = 12345678, week = 7 * 24 * 60 * 60;
    hint.Remember(campus, now);
    Check(!hint.Matches(env, now) && !std::filesystem::exists(file),
        "an unconfirmed portal never seeds a proxy retry");
    campus.portal = Observation::Portal::Teaching;
    hint.Remember(campus, now);
    struct stat info{};
    Check(stat(file.c_str(), &info) == 0 && (info.st_mode & 0777) == 0600,
        "confirmed physical signature is saved privately");
    hint.Remember(campus, now + 3600);
    nlohmann::json saved;
    Check(JsonStore::Read(file, saved) && saved == nlohmann::json{{"signature","00112233"},{"confirmedAt",now}},
        "fresh confirmations avoid rewriting the file or storing network addresses");
    Observation::CampusHint restarted(dir);
    auto changed = env;
    changed.defaultInterface = "utun9";
    Check(restarted.Matches(changed, now + 1) && Observation::SamePhysicalNetwork(env, changed),
        "the same recorded network is recognized across relaunch and a new tunnel");
    changed.physicalNetworkSignature = "33445566";
    Check(!restarted.Matches(changed, now + 1) && !Observation::SamePhysicalNetwork(env, changed),
        "matching private addresses on another network are insufficient");
    changed = env;
    changed.localIp = "192.0.2.3";
    Check(restarted.Matches(changed, now + 1) && !Observation::SamePhysicalNetwork(env, changed),
        "a renewed IP allows fresh discovery but invalidates an in-flight identity");
    Check(!restarted.Matches(env, now + week) && !restarted.Matches(env, now - 1),
        "expired and future timestamps cannot trigger a retry");
    env.physicalNetworkSignature.clear();
    campus.env = env;
    hint.Remember(campus, now);
    Check(hint.Matches(env, now + 1) && !restarted.Matches(env, now + 1) &&
        !hint.Matches(env, now + 1800), "a missing OS signature enables only a short in-process hint");
    changed = env;
    changed.dnsServers.clear();
    Check(!hint.Matches(changed, now + 1), "the unsigned fallback requires matching physical DNS");
    hint.ForgetUnsigned();
    Check(!hint.Matches(env, now + 1), "a link event discards the unsigned fallback");
    std::filesystem::remove_all(dir);
    return failures ? 1 : 0;
}
