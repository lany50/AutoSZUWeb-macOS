#pragma once

#include <nlohmann/json.hpp>
#include <string>

namespace GlobalCli
{
    // Read current global CLI symlink & shell PATH registration status.
    nlohmann::json Status();

    // Explicitly enable or disable ~/.local/bin/AutoSZUWeb and shell PATH entry.
    // Returns updated status JSON; sets error and returns empty object on failure.
    bool SetEnabled(bool enabled, nlohmann::json& statusOut, std::string& error);

    // Best-effort registration on normal .app startup unless user explicitly disabled it.
    void EnsureOnStartup();

    // Remove owned symlink and shell profile snippet during uninstall.
    bool Remove(std::string& error);
}
