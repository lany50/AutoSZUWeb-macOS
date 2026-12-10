#pragma once

#include "monitor_policy.h"

namespace ProxyAuth
{
    inline bool Retryable(Auth::Failure failure)
    {
        return failure == Auth::Failure::Transport || failure == Auth::Failure::Protocol ||
            failure == Auth::Failure::Rejected || failure == Auth::Failure::Server ||
            failure == Auth::Failure::NotCampus || failure == Auth::Failure::UnknownAcType;
    }

    // A remembered physical network only authorizes a second, credential-free observation.
    inline bool Investigate(Monitor::Action action, bool manual, bool rememberedCampus,
                            Observation::Session session, Observation::Internet external)
    {
        if (manual && action == Monitor::Action::Waiting) return true;
        if (external == Observation::Internet::Online) return false;
        if (action == Monitor::Action::Waiting) return rememberedCampus;
        return action == Monitor::Action::Uncertain && session == Observation::Session::Unknown;
    }

    enum class DirectAction { Login, Online, NoPortal, ChangedPortal, Uncertain };

    inline DirectAction AfterPause(bool manual, Observation::Portal previous, const Observation::Campus& campus,
                                   const Observation::InternetResult& direct)
    {
        if (!campus.Confirmed()) return DirectAction::NoPortal;
        if (previous != Observation::Portal::None && previous != campus.portal)
            return DirectAction::ChangedPortal;
        if (direct.state == Observation::Internet::Online)
            return DirectAction::Online;
        if (campus.session == Observation::Session::Online)
            return manual && direct.state == Observation::Internet::Captive && direct.campusIntercept
                ? DirectAction::Login : DirectAction::Online;
        if (manual || campus.session == Observation::Session::Offline || direct.campusIntercept)
            return DirectAction::Login;
        return DirectAction::Uncertain;
    }
}
