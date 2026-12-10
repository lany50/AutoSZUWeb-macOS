#include "proxy_pause.h"
#include "proxy_tunnel.h"

#include <algorithm>
#include <cerrno>
#include <chrono>
#include <cstring>
#include <dispatch/dispatch.h>
#include <fcntl.h>
#include <libproc.h>
#include <poll.h>
#include <spawn.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <thread>
#include <unistd.h>

extern char** environ;

namespace ProxyPause
{
    namespace
    {
        using namespace std::chrono_literals;
        using Clock = std::chrono::steady_clock;

        // Only a control byte crosses this local socket. The helper discovers and
        // validates the active service itself, before it accepts the stop command.
        constexpr char ready = 'A', stop = 'S', paused = 'P', absent = 'N', failed = 'F';
        constexpr char untouched = '-', restored = '+', restoreFailed = '!';
#ifdef AUTOSZUWEB_PROXY_PAUSE_TESTING
        constexpr auto maximumPause = 350ms;
#else
        constexpr auto maximumPause = 60s;
#endif

        bool Send(int fd, char value)
        {
            ssize_t n;
            do { n = send(fd, &value, 1, 0); } while (n < 0 && errno == EINTR);
            return n == 1;
        }

        char Receive(int fd, Clock::time_point deadline, const Operation::Cancelled& cancelled = {})
        {
            while (Clock::now() < deadline && !(cancelled && cancelled()))
            {
                pollfd p{fd, POLLIN, 0};
                const auto ms = std::chrono::ceil<std::chrono::milliseconds>(deadline - Clock::now());
                const auto interval = std::max(1ms, cancelled ? std::min(ms, 50ms) : ms);
                const int n = poll(&p, 1, static_cast<int>(interval.count()));
                if (n == 0 || (n < 0 && errno == EINTR)) continue;
                char value = 0;
                if (n < 0) return 0;
                const auto received = recv(fd, &value, 1, 0);
                if (received < 0 && errno == EINTR) continue;
                if (received != 1) return 0;
                return value;
            }
            return 0;
        }

        bool Released(int fd)
        {
            pollfd p{fd, POLLIN, 0};
            int n;
            do { n = poll(&p, 1, 0); } while (n < 0 && errno == EINTR);
            return n != 0;
        }

        bool IsParentChannel()
        {
            uid_t uid;
            gid_t gid;
            pid_t peer = -1;
            socklen_t length = sizeof(peer);
            char self[PROC_PIDPATHINFO_MAXSIZE], parent[PROC_PIDPATHINFO_MAXSIZE];
            return getpeereid(STDIN_FILENO, &uid, &gid) == 0 && uid == geteuid() &&
                getsockopt(STDIN_FILENO, SOL_LOCAL, LOCAL_PEERPID, &peer, &length) == 0 && peer == getppid() &&
                proc_pidpath(getpid(), self, sizeof(self)) > 0 &&
                proc_pidpath(getppid(), parent, sizeof(parent)) > 0 && std::strcmp(self, parent) == 0;
        }

        int Launch(int& child)
        {
            char self[PROC_PIDPATHINFO_MAXSIZE];
            if (proc_pidpath(getpid(), self, sizeof(self)) <= 0) return -1;
            int pair[2];
            if (socketpair(AF_UNIX, SOCK_STREAM, 0, pair) != 0) return -1;
            // No other process started by the menu app may keep the watchdog channel alive.
            const int on = 1;
            bool valid = true;
            for (int fd : pair)
                valid = valid && fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 &&
                    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof(on)) == 0;
            posix_spawn_file_actions_t actions;
            const bool actionsReady = posix_spawn_file_actions_init(&actions) == 0;
            posix_spawnattr_t attributes;
            const bool attrReady = posix_spawnattr_init(&attributes) == 0;
            char* args[] = {self, const_cast<char*>(HelperArgument), nullptr};
            pid_t pid = -1;
            const bool launched = valid && actionsReady && attrReady &&
                posix_spawn_file_actions_adddup2(&actions, pair[1], STDIN_FILENO) == 0 &&
                posix_spawnattr_setflags(&attributes, POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP) == 0 &&
                posix_spawnattr_setpgroup(&attributes, 0) == 0 &&
                posix_spawn(&pid, self, &actions, &attributes, args, environ) == 0;
            if (attrReady) posix_spawnattr_destroy(&attributes);
            if (actionsReady) posix_spawn_file_actions_destroy(&actions);
            close(pair[1]);
            if (!launched) { close(pair[0]); return -1; }
            child = pid;
            return pair[0];
        }

        void Reap(int child)
        {
            if (waitpid(child, nullptr, WNOHANG) != 0) return;
            // A stalled system call in the helper must not block authentication cleanup.
            dispatch_async_f(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0),
                reinterpret_cast<void*>(static_cast<intptr_t>(child)), [](void* context) {
                    const auto pid = static_cast<pid_t>(reinterpret_cast<intptr_t>(context));
                    while (waitpid(pid, nullptr, 0) < 0 && errno == EINTR) {}
                });
        }

        bool Reconnect(const ProxyTunnel::Connection& connection, bool sawDisconnect)
        {
            // A stop accepted just before cancellation can still be queued by macOS.
            if (!sawDisconnect) ProxyTunnel::WaitFor(connection, ProxyTunnel::State::Disconnected, 1500ms);
            for (int i = 0; i < 2; ++i)
            {
                if (ProxyTunnel::RequestStart(connection) &&
                    ProxyTunnel::WaitFor(connection, ProxyTunnel::State::Connected, 8s)) return true;
                if (i == 0) std::this_thread::sleep_for(250ms);
            }
            return false;
        }
    }

    int RunHelper()
    {
        constexpr int fd = STDIN_FILENO;
        if (!IsParentChannel()) return 2;
        std::optional<ProxyTunnel::Connection> connection;
        try { connection = ProxyTunnel::Connected(); }
        catch (...) { Send(fd, failed); Send(fd, untouched); return 1; }
        if (!connection) { Send(fd, absent); Send(fd, untouched); return 0; }
        if (!Send(fd, ready) || Receive(fd, Clock::now() + 5s) != stop || Released(fd))
        { Send(fd, untouched); return 0; }

        bool disconnected = false;
        try
        {
            if (!ProxyTunnel::RequestStop(*connection))
            { Send(fd, failed); Send(fd, untouched); return 1; }
            disconnected = ProxyTunnel::WaitFor(*connection, ProxyTunnel::State::Disconnected,
                6s, [] { return Released(STDIN_FILENO); });
            if (disconnected && Send(fd, paused))
                Receive(fd, Clock::now() + maximumPause);
            else if (!disconnected)
                Send(fd, failed);
        }
        catch (...) { Send(fd, failed); }
        bool ok = false;
        try { ok = Reconnect(*connection, disconnected); } catch (...) {}
        Send(fd, ok ? restored : restoreFailed);
        return ok ? 0 : 1;
    }

    Session::~Session() { Restore(); }

    BeginResult Session::Pause(const Operation::Cancelled& cancelled)
    {
        if (used) return BeginResult::Failed;
        used = true;
        if (cancelled && cancelled()) return BeginResult::Cancelled;
        channel = Launch(child);
        if (channel < 0) return BeginResult::Failed;
        try
        {
            char reply = Receive(channel, Clock::now() + 5s, cancelled);
            if (reply == ready && !(cancelled && cancelled()) && Send(channel, stop))
            {
                outcome = RestoreResult::Failed; // Require a definite response from the watchdog.
                // Stop submission can take 5 s, followed by a 6 s status check.
                reply = Receive(channel, Clock::now() + 13s, cancelled);
            }
            if (cancelled && cancelled()) { Restore(); return BeginResult::Cancelled; }
            if (reply == paused) return BeginResult::Paused;
            Restore();
            return reply == absent ? BeginResult::NoTunnel : BeginResult::Failed;
        }
        catch (...) { Restore(); throw; }
    }

    RestoreResult Session::Restore()
    {
        if (channel < 0) return outcome;
        shutdown(channel, SHUT_WR);
        // Includes a 5 s in-flight stop, settling, and two 10 s start + 8 s verification attempts.
        const auto deadline = Clock::now() + 48s;
        char reply;
        while ((reply = Receive(channel, deadline)) != 0)
        {
            if (reply == restored) { outcome = RestoreResult::Restored; break; }
            if (reply == untouched) { outcome = RestoreResult::NotNeeded; break; }
            if (reply == restoreFailed) { outcome = RestoreResult::Failed; break; }
        }
        close(channel);
        channel = -1;
        Reap(child);
        return outcome;
    }
}
