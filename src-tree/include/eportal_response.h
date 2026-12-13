#pragma once

#include "auth_policy.h"
#include "eportal_json.h"
#include <nlohmann/json.hpp>
#include <string>
#include <string_view>

namespace EPortal
{
    // Accept the requested PC callback, the older default callback, or bare JSON.
    // Parentheses inside a JSON message are not a callback wrapper.
    inline nlohmann::json LoginResponse(std::string_view body)
    {
        constexpr std::string_view space = " \t\r\n";
        const auto first = body.find_first_not_of(space);
        if (first == body.npos) return {};
        body = body.substr(first, body.find_last_not_of(space) - first + 1);
        if (body.front() != '{')
        {
            const auto open = body.find('(');
            const auto callback = body.substr(0, open);
            if (open == body.npos || (callback != "dr1003" && callback != "jsonpReturn")) return {};
            if (body.back() == ';') body.remove_suffix(1);
            if (body.back() != ')') return {};
            body = body.substr(open + 1, body.size() - open - 2);
        }
        return ParseJson(body);
    }

    // Dr.COM ePortal uses result=1 for success, result=0 for rejection.
    // Never let a rejection with result=0 become a successful login.
    inline bool LoginSucceeded(const nlohmann::json& response)
    {
        const auto it = response.find("result");
        if (it != response.end())
        {
            if (it->is_number_integer())
                return *it == 1;
            if (it->is_string())
                return it->get<std::string>() == "1";
            return false;
        }
        const auto message = response.find("msg");
        return message != response.end() && message->is_string() &&
            message->get<std::string>() == "认证成功";
    }

    // Only a short decimal status can leave the parser. A field named “code”
    // is still untrusted and may contain an account, URL or other arbitrary text.
    inline std::string SafeStatusCode(const nlohmann::json& response, const char* key)
    {
        const auto it = response.find(key);
        if (it == response.end() || !(it->is_number_integer() || it->is_string())) return {};
        const auto code = it->is_string() ? it->get<std::string>() : it->dump();
        if (code.empty() || code.size() > 3 || code.find_first_not_of("0123456789") != std::string::npos)
            return {};
        return std::string(" [") + key + "=" + code + "]";
    }

    inline void ReadOutcome(const nlohmann::json& response, Auth::Result& outcome)
    {
        if (!response.is_object())
        {
            outcome.ok = false;
            outcome.failure = Auth::Failure::Protocol;
            outcome.message = "宿舍区响应格式异常，未将响应正文写入日志";
            return;
        }
        const auto msg = response.find("msg");
        const auto reason = msg != response.end() && msg->is_string() ? msg->get<std::string>() : "";
        outcome.ok = LoginSucceeded(response);
        // ret_code=1 also occurs with an empty user. It is not a password error by itself.
        outcome.failure = outcome.ok ? Auth::Failure::None : Auth::ClassifyRejection(reason);
        outcome.message = std::string(outcome.ok ? "宿舍区认证成功" : "宿舍区认证服务器拒绝请求") +
            SafeStatusCode(response, "result") + SafeStatusCode(response, "ret_code");
    }
}
