#pragma once

#include <chrono>
#include <ctime>
#include <filesystem>
#include <string>
#include <utility>

namespace RuntimeStatus
{
    // Only the publisher thread owns this writer. The monotonic deadline schedules
    // heartbeats; wall time is the timestamp understood by the host.
    class Writer
    {
    public:
        using Clock = std::chrono::steady_clock;
        explicit Writer(std::filesystem::path path) : path_(std::move(path)) {}
        Clock::time_point Refresh(Clock::time_point now, std::time_t wallNow);
    private:
        std::filesystem::path path_;
        std::string lastPayload_;
        Clock::time_point deadline_{};
        std::time_t lastWall_{};
    };
}
