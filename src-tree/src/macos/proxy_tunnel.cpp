#include "proxy_tunnel.h"
#include <SystemConfiguration/SystemConfiguration.h>
#include <algorithm>
#include <cerrno>
#include <csignal>
#include <fcntl.h>
#include <spawn.h>
#include <sys/wait.h>
#include <thread>
#include <unistd.h>

namespace ProxyTunnel
{
    namespace
    {
        using namespace std::chrono_literals;

        struct Route
        {
            std::string serviceID;
            std::string interface;
        };

        std::string ReadString(CFDictionaryRef dictionary, CFStringRef key)
        {
            const auto value = CFDictionaryGetValue(dictionary, key);
            char buffer[128] = {};
            if (!value || CFGetTypeID(value) != CFStringGetTypeID() ||
                !CFStringGetCString(static_cast<CFStringRef>(value), buffer, sizeof(buffer),
                                    kCFStringEncodingUTF8)) return {};
            return buffer;
        }

        Route PrimaryRoute()
        {
            Route route;
            auto global = SCDynamicStoreCopyValue(nullptr, CFSTR("State:/Network/Global/IPv4"));
            if (global && CFGetTypeID(global) == CFDictionaryGetTypeID())
            {
                auto dictionary = static_cast<CFDictionaryRef>(global);
                route.serviceID = ReadString(dictionary, kSCDynamicStorePropNetPrimaryService);
                route.interface = ReadString(dictionary, kSCDynamicStorePropNetPrimaryInterface);
            }
            if (global) CFRelease(global);
            return route;
        }

        // Match the provider on the actual profile every time, including recovery by saved ID.
        SCNetworkConnectionRef Open(const Connection& connection)
        {
            if (connection.serviceID.size() != 36) return nullptr;
            const auto id = CFStringCreateWithBytes(nullptr,
                reinterpret_cast<const UInt8*>(connection.serviceID.data()), connection.serviceID.size(),
                kCFStringEncodingASCII, false);
            if (!id) return nullptr;
            const auto prefs = SCPreferencesCreate(nullptr, CFSTR("AutoSZUWeb"), nullptr);
            const auto service = prefs ? SCNetworkServiceCopy(prefs, id) : nullptr;
            const auto vpn = service ? SCNetworkServiceGetInterface(service) : nullptr;
            const auto provider = vpn ? SCNetworkInterfaceGetInterface(vpn) : nullptr;
            const auto type = vpn ? SCNetworkInterfaceGetInterfaceType(vpn) : nullptr;
            const auto subtype = provider ? SCNetworkInterfaceGetInterfaceType(provider) : nullptr;
            SCNetworkConnectionRef handle = nullptr;
            if (type && subtype && CFEqual(type, CFSTR("VPN")) &&
                CFEqual(subtype, CFSTR("com.crossutility.quantumult-x")))
                handle = SCNetworkConnectionCreateWithServiceID(nullptr, id, nullptr, nullptr);
            if (service) CFRelease(service);
            if (prefs) CFRelease(prefs);
            CFRelease(id);
            return handle;
        }

        State ReadState(SCNetworkConnectionRef handle)
        {
            switch (SCNetworkConnectionGetStatus(handle))
            {
            case kSCNetworkConnectionDisconnected:  return State::Disconnected;
            case kSCNetworkConnectionConnecting:    return State::Connecting;
            case kSCNetworkConnectionConnected:     return State::Connected;
            case kSCNetworkConnectionDisconnecting: return State::Disconnecting;
            default:                                return State::Unknown;
            }
        }

        // Use Apple's signed controller for Network Extension profiles. Our menu-bar app
        // has no private Network Extension configuration entitlement.
        bool RunController(const char* action, const Connection& connection)
        {
            constexpr char executable[] = "/usr/sbin/scutil";
            char* const args[] = {const_cast<char*>(executable), const_cast<char*>("--nc"),
                const_cast<char*>(action), const_cast<char*>(connection.serviceID.c_str()), nullptr};
            char* const environment[] = {nullptr};
            posix_spawnattr_t attributes;
            if (posix_spawnattr_init(&attributes) != 0) return false;
            const int configured = posix_spawnattr_setflags(&attributes, POSIX_SPAWN_CLOEXEC_DEFAULT);
            posix_spawn_file_actions_t files;
            if (configured != 0 || posix_spawn_file_actions_init(&files) != 0)
            {
                posix_spawnattr_destroy(&attributes);
                return false;
            }
            pid_t child = -1;
            const bool launched =
                posix_spawn_file_actions_addopen(&files, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0 &&
                posix_spawn_file_actions_addopen(&files, STDOUT_FILENO, "/dev/null", O_WRONLY, 0) == 0 &&
                posix_spawn_file_actions_addopen(&files, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0 &&
                posix_spawn(&child, executable, &files, &attributes, args, environment) == 0;
            posix_spawn_file_actions_destroy(&files);
            posix_spawnattr_destroy(&attributes);
            if (!launched) return false;

            int status = 0;
            const auto deadline = std::chrono::steady_clock::now() + 5s;
            while (std::chrono::steady_clock::now() < deadline)
            {
                const auto result = waitpid(child, &status, WNOHANG);
                // An interrupted controller may already have submitted the request.
                if (result == child) return !WIFEXITED(status) || WEXITSTATUS(status) == 0;
                if (result < 0 && errno != EINTR) return false;
                std::this_thread::sleep_for(25ms);
            }
            kill(child, SIGKILL);
            while (waitpid(child, &status, 0) < 0 && errno == EINTR) {}
            // The request may already have reached the provider. Retain the caller's
            // restoration obligation and let the bounded native state check decide.
            return true;
        }
    }

    std::optional<Connection> Connected()
    {
        Connection connection{PrimaryRoute().serviceID};
        if (Status(connection) == State::Connected) return connection;
        return std::nullopt;
    }

    State Status(const Connection& connection)
    {
        const auto handle = Open(connection);
        if (!handle) return State::Unknown;
        const State state = ReadState(handle);
        CFRelease(handle);
        return state;
    }

    bool RequestStop(const Connection& connection)
    {
        const auto handle = Open(connection);
        if (!handle) return false;
        const bool accepted = PrimaryRoute().serviceID == connection.serviceID &&
            ReadState(handle) == State::Connected && RunController("stop", connection);
        CFRelease(handle);
        return accepted;
    }

    bool RequestStart(const Connection& connection)
    {
        const auto handle = Open(connection);
        if (!handle) return false;
        auto state = ReadState(handle);
        // A cancelled authentication can begin restoring before the stop finishes.
        const auto deadline = std::chrono::steady_clock::now() + 5s;
        while (state == State::Disconnecting && std::chrono::steady_clock::now() < deadline)
        {
            std::this_thread::sleep_for(100ms);
            state = ReadState(handle);
        }
        const auto route = PrimaryRoute();
        const bool otherTunnel = route.serviceID != connection.serviceID &&
            (route.interface.rfind("utun", 0) == 0 || route.interface.rfind("ppp", 0) == 0 ||
             route.interface.rfind("ipsec", 0) == 0);
        // A stop may already be queued while the last reported status still says connected.
        // Submit an explicit start in that case as well.
        const bool canStart = state == State::Disconnected || state == State::Connected ||
                              state == State::Connecting;
        const bool accepted = canStart && !otherTunnel && RunController("start", connection);
        CFRelease(handle);
        return accepted;
    }

    bool WaitFor(const Connection& connection, State desired, std::chrono::milliseconds timeout,
                 const Operation::Cancelled& cancelled)
    {
        const auto handle = Open(connection);
        if (!handle) return false;
        const auto deadline = std::chrono::steady_clock::now() + timeout;
        bool reached = false;
        while (!cancelled || !cancelled())
        {
            const auto state = ReadState(handle);
            reached = state == desired;
            if (reached || state == State::Unknown || std::chrono::steady_clock::now() >= deadline)
                break;
            std::this_thread::sleep_until(std::min(deadline, std::chrono::steady_clock::now() + 100ms));
        }
        CFRelease(handle);
        return reached;
    }
}
