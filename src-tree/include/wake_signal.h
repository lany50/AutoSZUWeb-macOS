#pragma once
#include <chrono>
#include <cstdint>

namespace WakeSignal
{
    enum Reason : uint32_t { None = 0, Network = 1, Wake = 2, Settings = 4,
                              Manual = 8, Diagnostic = 16, CaptivePrompt = 32 };
    void Notify(uint32_t reasons);
    uint32_t Wait(std::chrono::milliseconds duration);
    uint32_t Take();
    // Changes invalidate in-flight network work even after another consumer takes the event.
    uint64_t Generation();
    // A requested tunnel transition can change routes, but must never consume wake/settings cancellation.
    uint64_t ControlGeneration();
}
namespace NativeEvents { bool Start(); }

#ifdef __APPLE__
#include "operation.h"
namespace Observation { struct Campus; struct InternetResult; }
namespace Auth { struct Verified; }
namespace NativeEvents
{
    bool ReportPortalRecovery(const Observation::Campus& campus, const Auth::Verified& verified,
                              const Operation::Cancelled& stale);
    bool ReportOnlineSession(const Observation::Campus& campus, const Observation::InternetResult& current,
                             const Observation::InternetResult& direct, const Operation::Cancelled& stale);
}
#endif

#ifdef __OBJC__
#include <CoreFoundation/CoreFoundation.h>
#include <string>
namespace NativeEvents
{
    bool NewCaptivePrompt(const std::string& interfaceName, CFPropertyListRef state,
                          const std::string& monitoredInterface);
}
#endif
