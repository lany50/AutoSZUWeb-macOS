#include "proxy_pause.h"
#include "proxy_tunnel.h"

#include <chrono>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <spawn.h>
#include <stdexcept>
#include <sys/wait.h>
#include <thread>
#include <unistd.h>

extern char** environ;
using namespace std::chrono_literals;
namespace fs = std::filesystem;

namespace
{
    const char* scenario() { return std::getenv("AUTOSZU_TEST_PAUSE_SCENARIO"); }
    fs::path trace() { return fs::path(std::getenv("AUTOSZU_TEST_PAUSE_DIR")) / scenario(); }
    void record(char event) { std::ofstream(trace(), std::ios::app) << event; }
    std::string events()
    {
        std::ifstream in(trace());
        return {std::istreambuf_iterator<char>(in), std::istreambuf_iterator<char>()};
    }
    void select(const char* name) { setenv("AUTOSZU_TEST_PAUSE_SCENARIO", name, 1); }
    bool named(const char* name) { return std::string(scenario()) == name; }
    int failures = 0;
    void check(bool condition, const char* message)
    {
        std::cout << (condition ? "PASS " : "FAIL ") << message << '\n';
        if (!condition) ++failures;
    }
}

// This executable has no SystemConfiguration or real tunnel controller linked.
namespace ProxyTunnel
{
    namespace { State state = State::Connected; }
    std::optional<Connection> Connected()
    {
        if (named("cancel-at-selection")) {
            record('Q');
            std::this_thread::sleep_for(100ms);
        }
        if (named("inactive")) return std::nullopt;
        return Connection{"original"};
    }
    State Status(const Connection&) { return state; }
    bool RequestStop(const Connection& connection)
    {
        if (connection.serviceID != "original" || state != State::Connected) std::abort();
        record('S');
        if (named("rejected")) return false;
        state = State::Disconnecting;
        return true;
    }
    bool RequestStart(const Connection& connection)
    {
        if (connection.serviceID != "original") std::abort();
        const bool first = events().find('R') == std::string::npos;
        record('R');
        if (named("restore-failure") || (named("restore-retry") && first)) return false;
        state = State::Connecting;
        return true;
    }
    bool WaitFor(const Connection&, State desired, std::chrono::milliseconds,
                 const Operation::Cancelled& cancelled)
    {
        if (desired == State::Disconnected && cancelled)
        {
            if (named("stop-exception")) throw std::runtime_error("state unavailable");
            if (named("stop-timeout")) return false;
            if (named("cancel-during-stop"))
            {
                for (int i = 0; i < 100 && !cancelled(); ++i) std::this_thread::sleep_for(10ms);
                return false;
            }
        }
        state = desired;
        record(desired == State::Disconnected ? 'D' : 'C');
        return true;
    }
}

int main(int argc, char** argv)
{
    using namespace ProxyPause;
    if (argc == 2 && std::string(argv[1]) == HelperArgument) return RunHelper();
    if (argc == 2 && std::string(argv[1]) == "--exit-during-pause")
    {
        Session session;
        if (session.Pause() != BeginResult::Paused) _exit(1);
        _exit(0); // Killed auth process: deliberately skip destructors.
    }
    char directory[] = "/tmp/autoszu-proxy-pause-XXXXXX";
    if (!mkdtemp(directory)) return 2;
    setenv("AUTOSZU_TEST_PAUSE_DIR", directory, 1);

    select("success");
    {
        Session session;
        check(session.Pause() == BeginResult::Paused && events() == "SD", "login waits for confirmed tunnel stop");
        check(session.Restore() == RestoreResult::Restored && events() == "SDRC", "returns after the original tunnel reconnects");
        check(session.Restore() == RestoreResult::Restored && events() == "SDRC", "restoration is idempotent");
    }
    select("inactive");
    {
        Session session;
        check(session.Pause() == BeginResult::NoTunnel && session.Restore() == RestoreResult::NotNeeded &&
            events().empty(), "initially inactive tunnel is left off");
    }
    select("rejected");
    {
        Session session;
        check(session.Pause() == BeginResult::Failed && session.Restore() == RestoreResult::NotNeeded &&
            events() == "S", "a rejected stop cannot start a tunnel");
    }
    select("cancel-at-selection");
    {
        Session session;
        check(session.Pause([] { return !events().empty(); }) == BeginResult::Cancelled &&
            session.Restore() == RestoreResult::NotNeeded && events() == "Q",
            "cancellation while selecting the tunnel prevents the stop request");
    }
    select("cancel-during-stop");
    {
        Session session;
        check(session.Pause([] { return !events().empty(); }) == BeginResult::Cancelled &&
            session.Restore() == RestoreResult::Restored && events() == "SDRC",
            "cancellation after an accepted stop waits for restoration");
    }
    for (const auto name : {"stop-timeout", "stop-exception"})
    {
        select(name);
        Session session;
        check(session.Pause() == BeginResult::Failed && session.Restore() == RestoreResult::Restored &&
            events() == "SDRC", "an unconfirmed stop is restored after timeout or exception");
    }
    select("restore-failure");
    {
        Session session;
        check(session.Pause() == BeginResult::Paused && session.Restore() == RestoreResult::Failed &&
            events() == "SDRR", "unsuccessful reconnect is retried and reported");
    }
    select("restore-retry");
    {
        Session session;
        check(session.Pause() == BeginResult::Paused && session.Restore() == RestoreResult::Restored &&
            events() == "SDRRC", "transient reconnect failure recovers on the second try");
    }
#ifdef AUTOSZUWEB_PROXY_PAUSE_TESTING
    select("hard-deadline");
    {
        Session session;
        const auto result = session.Pause();
        for (int i = 0; i < 200 && events() != "SDRC"; ++i) std::this_thread::sleep_for(10ms);
        check(result == BeginResult::Paused && events() == "SDRC" && session.Restore() == RestoreResult::Restored,
            "watchdog reconnects if a live authentication process hangs");
    }
#endif
    select("unwind");
    try
    {
        Session session;
        if (session.Pause() == BeginResult::Paused) throw std::runtime_error("auth exception");
    }
    catch (const std::runtime_error&) {}
    check(events() == "SDRC", "exception in authentication restores the tunnel");

    select("orphan");
    pid_t child = -1;
    char* args[] = {argv[0], const_cast<char*>("--exit-during-pause"), nullptr};
    int status = -1;
    if (posix_spawn(&child, argv[0], nullptr, nullptr, args, environ) == 0)
        waitpid(child, &status, 0);
    for (int i = 0; i < 200 && events() != "SDRC"; ++i) std::this_thread::sleep_for(10ms);
    check(status == 0 && events() == "SDRC", "watchdog reconnects after the auth process exits without cleanup");
    select("manual-invocation");
    check(RunHelper() == 2 && events().empty(), "direct helper invocation cannot change a tunnel");
    fs::remove_all(directory);
    return failures ? 1 : 0;
}
