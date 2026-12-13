#pragma once

#include <arpa/inet.h>
#include <curl/curl.h>
#include <string>

namespace EPortal
{
    inline bool ValidUserIp(const std::string& ip)
    {
        in_addr address{};
        char canonical[INET_ADDRSTRLEN];
        if (inet_pton(AF_INET, ip.c_str(), &address) != 1 ||
            !inet_ntop(AF_INET, &address, canonical, sizeof(canonical)) || ip != canonical)
            return false;
        const auto value = ntohl(address.s_addr);
        return (value >> 24) == 10 || (value >> 20) == 0xac1 || (value >> 16) == 0xc0a8;
    }

    inline bool ValidUserMac(const std::string& mac)
    {
        return mac.size() == 12 && mac.find_first_not_of("0123456789abcdefABCDEF") == std::string::npos;
    }

    inline bool ServiceUnavailable(long status)
    {
        return status == 429 || (status >= 500 && status < 600);
    }

    // The PC portal identifies the client on the campus side of a dorm router.
    // Never substitute the Mac's local address or use a redirect as the login URL.
    inline std::string LoginUrl(CURL* curl, const std::string& account, const std::string& password,
                                const std::string& ip, const std::string& mac, unsigned cacheKey)
    {
        if (!ValidUserIp(ip) || (!mac.empty() && !ValidUserMac(mac))) return {};
        char* user = curl_easy_escape(curl, account.c_str(), static_cast<int>(account.size()));
        char* pass = curl_easy_escape(curl, password.c_str(), static_cast<int>(password.size()));
        std::string url;
        if (user && pass)
            url = "http://172.30.255.42:801/eportal/portal/login?callback=dr1003&login_method=1"
                  "&user_account=%2C0%2C" + std::string(user) + "&user_password=" + pass +
                  "&wlan_user_ip=" + ip + "&wlan_user_ipv6=&wlan_user_mac=" +
                  (mac.empty() ? "000000000000" : mac) + "&wlan_ac_ip=&wlan_ac_name="
                  "&jsVersion=4.1.3&terminal_type=1&lang=zh&v=" + std::to_string(cacheKey);
        curl_free(user);
        curl_free(pass);
        return url;
    }
}
