#pragma once

#include <CoreFoundation/CoreFoundation.h>
#include <nlohmann/json.hpp>
#include <string>
#include <string_view>

namespace EPortal
{
    inline nlohmann::json ParseJson(std::string_view bytes)
    {
        auto json = nlohmann::json::parse(bytes, nullptr, false);
        if (!json.is_discarded()) return json;
        // Some display fields in the real JSONP use GBK. Decode the complete payload
        // before parsing: GB18030 multibyte characters can include an ASCII backslash.
        auto decoded = CFStringCreateWithBytes(nullptr, reinterpret_cast<const UInt8*>(bytes.data()),
            bytes.size(), kCFStringEncodingGB_18030_2000, false);
        if (!decoded) return {};
        const auto length = CFStringGetLength(decoded);
        std::string utf8(CFStringGetMaximumSizeForEncoding(length, kCFStringEncodingUTF8), '\0');
        CFIndex written = 0;
        const auto converted = CFStringGetBytes(decoded, CFRangeMake(0, length), kCFStringEncodingUTF8,
            0, false, reinterpret_cast<UInt8*>(utf8.data()), utf8.size(), &written);
        CFRelease(decoded);
        if (converted != length) return {};
        utf8.resize(written);
        return nlohmann::json::parse(utf8, nullptr, false);
    }
}
