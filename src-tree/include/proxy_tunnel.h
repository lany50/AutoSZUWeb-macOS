#pragma once

#include "operation.h"
#include <chrono>
#include <optional>
#include <string>

namespace ProxyTunnel
{
    struct Connection
    {
        std::string serviceID;
    };

    enum class State { Unknown, Disconnected, Connecting, Connected, Disconnecting };

    // The connected Quantumult X service that owns the default IPv4 route.
    std::optional<Connection> Connected();
    State Status(const Connection& connection);

    // Submission is asynchronous. Only an accepted stop creates a duty to restore.
    bool RequestStop(const Connection& connection);
    bool RequestStart(const Connection& connection);
    bool WaitFor(const Connection& connection, State desired, std::chrono::milliseconds timeout,
                 const Operation::Cancelled& cancelled = {});
}
