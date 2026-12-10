#pragma once

#include "network_observation.h"
#include <ctime>
#include <filesystem>

namespace Observation
{
    // Used only to decide whether to probe again with the proxy paused.
    // Call Remember only after a fresh positive DetectCampus result.
    class CampusHint
    {
    public:
        explicit CampusHint(const std::filesystem::path& dataDirectory);
        void Remember(const Campus& campus, std::time_t now = std::time(nullptr));
        bool Matches(const Environment& network, std::time_t now = std::time(nullptr)) const;
        void ForgetUnsigned() { recentNetwork = {}; recentAt = 0; }

    private:
        std::filesystem::path file;
        std::string signature;
        std::time_t confirmedAt = 0;
        Environment recentNetwork;
        std::time_t recentAt = 0;
    };
}
