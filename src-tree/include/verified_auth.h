#pragma once

#include "auth_policy.h"
#include "campus_hint.h"
#include "wake_signal.h"

namespace Auth
{
    // Only saved credentials participate. The key binds the receipt to the
    // encrypted pair, independently of changes to ordinary preferences.
    std::string SavedCredentialKey(const std::string& encryptedAccount, const std::string& encryptedPassword);
    struct DormitoryGuard
    {
        Failure failure = Failure::None;
        int retryAfter = 0;
        bool accepted = false;
        std::string revision;
    };
    DormitoryGuard ReadDormitoryGuard(const std::string& key);

    struct Verified
    {
        Auth::Result auth;
        Observation::Portal portal = Observation::Portal::None;
        Observation::InternetResult current;
        Observation::InternetResult direct;
        bool pauseAttempted = false;
        bool restoreFailed = false;
        bool sessionUncertain = false;
        bool dormitoryVerificationPending = false;
        bool dormitoryDeferred = false; // A newer saved-credential result prevented submission.
        bool Recovered() const
        {
            return current.state == Observation::Internet::Online && !dormitoryVerificationPending;
        }
        // A submitted login can be acknowledged before connectivity recovers. When
        // no login was submitted, a portal session alone is not a successful retry.
        bool CommandSucceeded() const
        {
            return !restoreFailed && auth.failure == Failure::None &&
                (auth.ok || (auth.alreadyOnline && Recovered()));
        }
    };

    // During a requested QX switch only its route changes are expected. Keep the original
    // physical-network, wake and settings checks alive, then start a fresh generation.
    struct Route
    {
        uint64_t control = WakeSignal::ControlGeneration();
        uint64_t generation = WakeSignal::Generation();
        Observation::Environment env = Observation::ReadEnvironment();
        Operation::Cancelled settingsChanged;
        std::string savedCredentialKey;

        bool Interrupted() const;
        bool Cancelled() const;
        bool Stale() const;
#ifdef __APPLE__
        bool AwaitRoute(const Observation::Environment& original, bool tunnel);
#endif
    };

    Observation::InternetResult Probe(const Operation::Cancelled& cancelled, const Observation::Environment& env);
    Verified RunVerifiedAuth(const std::string& account, const std::string& password,
        const Observation::Campus& context, bool manual, Route& route, Observation::CampusHint& hint,
        bool allowPause, bool investigate = false);
}
