#include "campus_hint.h"
#include "json_store.h"

namespace Observation
{
    namespace
    {
        constexpr std::time_t day = 24 * 60 * 60;
        bool Fresh(std::time_t when, std::time_t now, std::time_t limit)
        {
            return when > 0 && now >= when && now - when < limit;
        }
    }

    CampusHint::CampusHint(const std::filesystem::path& dataDirectory)
    {
        if (dataDirectory.empty()) return;
        file = dataDirectory / "campus-hint.json";
        nlohmann::json data;
        if (!JsonStore::Read(file, data) || !data.is_object()) return;
        const auto saved = data.find("signature"), timestamp = data.find("confirmedAt");
        if (saved != data.end() && saved->is_string() &&
            timestamp != data.end() && timestamp->is_number_integer())
        {
            signature = saved->get<std::string>();
            confirmedAt = timestamp->get<std::time_t>();
        }
    }

    void CampusHint::Remember(const Campus& campus, std::time_t now)
    {
        if (!campus.Confirmed() || campus.env.interfaceName.empty() ||
            campus.env.localIp.empty() || campus.env.router.empty()) return;
        recentNetwork = campus.env;
        recentAt = now;
        const auto& hash = campus.env.physicalNetworkSignature;
        if (hash.empty() || file.empty() || (hash == signature && Fresh(confirmedAt, now, day))) return;
        std::string error;
        nlohmann::json data{{"signature", hash}, {"confirmedAt", now}};
        if (JsonStore::AtomicReplacePrivateFile(file, data.dump(), error))
        {
            signature = hash;
            confirmedAt = now;
        }
    }

    bool CampusHint::Matches(const Environment& network, std::time_t now) const
    {
        if (Fresh(recentAt, now, 30 * 60) && SamePhysicalNetwork(recentNetwork, network)) return true;
        return !network.interfaceName.empty() && !network.localIp.empty() && !network.router.empty() &&
            Fresh(confirmedAt, now, 7 * day) && !signature.empty() && signature == network.physicalNetworkSignature;
    }
}
