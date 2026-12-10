#pragma once

#include "operation.h"

namespace ProxyPause
{
    inline constexpr char HelperArgument[] = "--restore-proxy-helper";
    int RunHelper();

    enum class BeginResult { Paused, NoTunnel, Failed, Cancelled };
    enum class RestoreResult { NotNeeded, Restored, Failed };

    // One authentication attempt. Keep the authentication lock until Restore returns.
    class Session
    {
    public:
        Session() = default;
        Session(const Session&) = delete;
        Session& operator=(const Session&) = delete;
        ~Session();

        BeginResult Pause(const Operation::Cancelled& cancelled = {});
        RestoreResult Restore();

    private:
        int channel = -1;
        int child = -1;
        bool used = false;
        RestoreResult outcome = RestoreResult::NotNeeded;
    };
}
