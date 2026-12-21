#pragma once

#include "network_observation.h"

namespace WiFiRecovery
{
    enum class Result { Requested, Changed, Unavailable, Failed };
    // Observes only. A verified teaching campus must still be on the same physical
    // network. No scan, location prompt, association, or preference changes.
    bool Ready(const Observation::Campus& campus);
    const char* Readiness(const Observation::Campus& campus);
    // Caller owns the authentication lock and just reconfirmed the physical
    // portal, the online session, and failure of both internet paths. Requested
    // is never proof of internet recovery: the monitor must verify afterwards.
    Result Reassociate(const Observation::Campus& campus,
                       const Operation::Cancelled& cancelled = {});

    namespace Detail
    {
        enum class Link { Original, Detached, Settling, OtherOrUnknown, PowerOff, Other };
        inline bool SavedSSIDInPreferredList(const std::string& output, const std::string& ssid)
        {
            if (ssid.empty()) return false;
            size_t pos = output.find('\n');
            if (pos == std::string::npos) return false; // skip header line
            ++pos;
            while (pos < output.size())
            {
                size_t end = output.find('\n', pos);
                if (end == std::string::npos) end = output.size();
                size_t lineStart = pos;
                size_t lineEnd = end;
                if (lineEnd > lineStart && output[lineEnd - 1] == '\r') --lineEnd;
                if (lineStart < lineEnd && output[lineStart] == '\t') ++lineStart;
                if (lineEnd - lineStart == ssid.size() &&
                    output.compare(lineStart, ssid.size(), ssid) == 0)
                    return true;
                pos = (end < output.size()) ? end + 1 : output.size();
            }
            return false;
        }
        // Backend calls are synchronous. Check external cancellation right up to
        // detachment. The link change we cause ourselves cancels the old monitor
        // generation, so after this point use actual Wi-Fi state for restoration.
        template <typename Backend>
        Result Perform(Backend& b, const Operation::Cancelled& cancelled)
        {
            if (cancelled && cancelled()) return Result::Changed;
            if (!b.prepare()) return Result::Unavailable;
            if (!b.samePhysical() || b.link() != Link::Original ||
                (cancelled && cancelled())) return Result::Changed;
            b.detach();
            auto settledLink = [&]() {
                auto value = b.link();
                for (unsigned i = 0; value == Link::Settling && i < 10; ++i)
                {
                    b.waitBriefly();
                    value = b.link();
                }
                return value;
            };
            const auto oursOrDetached = [](Link s) {
                return s == Link::Original || s == Link::Detached;
            };
            if (!oursOrDetached(settledLink())) return Result::Changed;
            if (!b.stillSaved()) return Result::Unavailable;
            if (b.join()) return Result::Requested;
            const auto next = settledLink();
            if (next == Link::Original) return Result::Requested;  // auto-joined
            if (next != Link::Detached) return Result::Changed;
            // A native error may leave the radio temporarily unassociated. Make
            // one bounded request to the OS for the identical saved SSID. Never
            // retry a user-selected replacement or turn a disabled radio on.
            if (!b.stillSaved() || b.link() != Link::Detached) return Result::Changed;
            if (b.restore()) return Result::Requested;
            const auto end = settledLink();
            return end == Link::Original ? Result::Requested :
                (end == Link::Detached ? Result::Failed : Result::Changed);
        }
    }
    // Reads the Wi-Fi association even before an IP address is assigned. Other and
    // PowerOff are positive observations. Missing identity is never a switch.
    // An empty interface is resolved only when CoreWLAN reports exactly one.
    Detail::Link CurrentLink(const std::string& originalInterface);

}
