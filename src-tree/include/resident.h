#pragma once

#include <string>

namespace Resident
{
    struct Info
    {
        bool running = false;
        bool owned = false;
        long long pid = 0;
        std::string hint;
    };

    Info CheckStatus();
    bool Start(std::string& error);
    bool Stop(std::string& error);
    bool Restart(std::string& error);
}
