#include "eportal_response.h"
#include "eportal_request.h"
#include "network.h"
#include "status.h"

#include <iostream>

int main()
{
    int failures = 0;
    const auto check = [&](bool condition, const char* name) {
        std::cout << (condition ? "PASS " : "FAIL ") << name << '\n';
        if (!condition) ++failures;
    };
    using nlohmann::json;
    check(EPortal::ValidUserIp("10.0.0.6") && EPortal::ValidUserIp("172.16.0.1") &&
          EPortal::ValidUserIp("172.31.254.1") && EPortal::ValidUserIp("192.168.0.9"),
          "campus-side user addresses support the three private IPv4 ranges");
    for (const auto* ip : {"", "172.15.0.1", "172.32.0.1", "192.169.1.2", "127.0.0.1",
                           "169.254.0.2", "10.256.0.1", "10.1.2.3&x=1", "010.0.0.1"})
        check(!EPortal::ValidUserIp(ip), "malformed and non-private user addresses cannot enter a login");
    check(!EPortal::ValidUserIp(std::string("10.0.0.1\0x", 10)) && EPortal::ValidUserMac("aAbBccDdeeFf") &&
          !EPortal::ValidUserMac("abc123") && !EPortal::ValidUserMac("0102030405&x"),
          "address validation rejects embedded NUL and non-hex device data");
    auto* curl = curl_easy_init();
    if (!curl) return 1;
    const auto url = EPortal::LoginUrl(curl, "a,+@b", "P% &=+#?", "172.27.0.4", "aabbccddeeff", 1234);
    check(url ==
          "http://172.30.255.42:801/eportal/portal/login?callback=dr1003&login_method=1"
          "&user_account=%2C0%2Ca%2C%2B%40b&user_password=P%25%20%26%3D%2B%23%3F"
          "&wlan_user_ip=172.27.0.4&wlan_user_ipv6=&wlan_user_mac=aabbccddeeff&wlan_ac_ip=&wlan_ac_name="
          "&jsVersion=4.1.3&terminal_type=1&lang=zh&v=1234",
          "PC login uses the fixed endpoint, exact portal fields and escaped synthetic credentials");
    check(EPortal::LoginUrl(curl, "a", "b", "10.0.0.1", "", 77).find("&wlan_user_mac=000000000000&") != std::string::npos &&
          EPortal::LoginUrl(curl, "a", "b", "10.0.0.1", "bad&input", 77).empty() &&
          EPortal::LoginUrl(curl, "a", "b", "", "000000000000", 77).empty(),
          "only an absent MAC receives the PC default and a missing IP cannot build a request");
    curl_easy_cleanup(curl);
    check(!EPortal::LoginSucceeded(json::parse(
        R"({"result":0,"msg":"无法获取用户认证账号！","ret_code":"1"})")),
        "live portal rejection is never success");
    check(!EPortal::LoginSucceeded({{"result", 0}, {"msg", "认证失败"}}),
        "rejected password remains rejected");
    check(EPortal::LoginSucceeded({{"result", 1}, {"msg", "认证成功"}}),
        "numeric success");
    check(EPortal::LoginSucceeded({{"result", "1"}, {"msg", "认证成功"}}),
        "string success");
    check(!EPortal::LoginSucceeded({{"msg", "未认证成功"}}),
        "negated success text is not success");
    check(!EPortal::LoginSucceeded({}), "empty response is not success");
    Auth::Result outcome;
    EPortal::ReadOutcome(EPortal::LoginResponse(" \r\ndr1003({\"result\":1});\n"), outcome);
    check(outcome.ok && outcome.failure == Auth::Failure::None, "the PC callback can acknowledge login");
    EPortal::ReadOutcome(EPortal::LoginResponse(
        R"(jsonpReturn({"result":0,"ret_code":"1","msg":"无法获取用户认证账号！"});)"), outcome);
    check(!outcome.ok && outcome.failure == Auth::Failure::Rejected,
          "ret_code 1 alone does not establish a password error");
    EPortal::ReadOutcome(EPortal::LoginResponse(
        R"JSON({"result":0,"ret_code":1,"msg":"密码错误 (fixture-private)"})JSON"), outcome);
    check(!outcome.ok && outcome.failure == Auth::Failure::Credentials &&
          outcome.message.find("fixture-private") == std::string::npos,
          "parentheses in a bare JSON message preserve genuine password refusal and stay private");
    EPortal::ReadOutcome(EPortal::LoginResponse(
        "dr1003({\"result\":0,\"msg\":\"\xc3\xdc\xc2\xeb\xb4\xed\xce\xf3\",\"ret_code\":1});"), outcome);
    check(!outcome.ok && outcome.failure == Auth::Failure::Credentials,
          "a GB18030 password refusal blocks retries just like UTF-8");
    EPortal::ReadOutcome(EPortal::LoginResponse(R"(unexpected({"result":1});)"), outcome);
    check(!outcome.ok && outcome.failure == Auth::Failure::Protocol, "a mismatched callback cannot assert success");
    EPortal::ReadOutcome({{"result", 0}, {"ret_code", "1"},
                          {"msg", "invalid credentials fixture-private-response"}}, outcome);
    check(!outcome.ok && outcome.failure == Auth::Failure::Credentials &&
          outcome.message.find("fixture-private") == std::string::npos &&
          outcome.message.find("[ret_code=1]") != std::string::npos,
          "portal rejection preserves classification and numeric status, without echoing response text");
    EPortal::ReadOutcome({{"result", "fixture-private-result"}, {"ret_code", "12345678"},
                          {"msg", "设备数受限 fixture-private-details"}}, outcome);
    check(outcome.failure == Auth::Failure::AccountRestricted && outcome.message.find('[') == std::string::npos &&
          outcome.message.find("fixture-private") == std::string::npos,
          "unrecognized and overlong portal status fields stay private");
    Status::RecordAuth(true, "test", "127.0.0.1", "");
    check(Status::Get().state == Status::State::Authenticating &&
        Status::Get().onlineSince == 0,
        "portal success waits for external connectivity verification");
    Status::SetState(Status::State::Online);
    check(Status::Get().onlineSince > 0, "verified connectivity starts uptime");
    const auto ip = GetLocalIp();
    std::cout << "Physical IP: " << ip << '\n';
    check(!ip.empty() && ip != "198.19.0.1", "VPN address does not hide Wi-Fi changes");
    return failures ? 1 : 0;
}
