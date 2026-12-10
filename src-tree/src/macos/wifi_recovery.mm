#include "wifi_recovery.h"
#include "file_path.h"
#import <CoreWLAN/CoreWLAN.h>
#import <Foundation/Foundation.h>
#import <SystemConfiguration/SystemConfiguration.h>
#include <algorithm>
#include <chrono>
#include <cerrno>
#include <csignal>
#include <fcntl.h>
#include <spawn.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <thread>
#include <unistd.h>

namespace WiFiRecovery
{
    namespace
    {
        NSString* const CampusSSID = @"SZU_WLAN";

        bool ValidProfile(const std::string& s)
        {
            return s.size() == 64 && std::all_of(s.begin(), s.end(), [](unsigned char c) {
                return (c >= '0' && c <= '9') || (c >= 'A' && c <= 'F') || (c >= 'a' && c <= 'f');
            });
        }

        // macOS hides SSID and BSSID from a background process without Location
        // permission. Its SC state can still expose an opaque per-profile ID.
        // This value is an optional equality token. No decoding or guessing.
        std::string CurrentProfile(NSString* name)
        {
            NSString* key = [NSString stringWithFormat:@"State:/Network/Interface/%@/AirPort", name];
            CFPropertyListRef value = SCDynamicStoreCopyValue(nullptr, (__bridge CFStringRef)key);
            char buf[65] = {};
            if (value && CFGetTypeID(value) == CFDictionaryGetTypeID())
            {
                auto token = CFDictionaryGetValue(static_cast<CFDictionaryRef>(value), CFSTR("ProfileID"));
                if (token && CFGetTypeID(token) == CFStringGetTypeID())
                    CFStringGetCString(static_cast<CFStringRef>(token), buf, sizeof(buf), kCFStringEncodingASCII);
            }
            if (value) CFRelease(value);
            return ValidProfile(buf) ? buf : "";
        }

        // The installation may deliberately bind one verified campus Wi-Fi
        // profile. Never automatically learn a network from its portal or infer
        // its name from whichever saved SSID happens to be within radio range.
        std::string EnrolledProfile(const std::string& iface)
        {
            auto root = GetUsersFolderPath();
            if (root.empty()) return {};
            const auto path = root / "AutoSZUWeb" / "campus-wifi-profile";
            int fd = open(path.c_str(), O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
            if (fd == -1) return {};
            struct stat s {};
            char bytes[128] = {};
            ssize_t n = -1;
            if (fstat(fd, &s) == 0 && S_ISREG(s.st_mode) && s.st_uid == geteuid() &&
                (s.st_mode & 0777) == 0600 && s.st_size > 0 && s.st_size < static_cast<off_t>(sizeof(bytes)))
                n = read(fd, bytes, sizeof(bytes));
            close(fd);
            if (n < 1 || n != s.st_size) return {};
            std::string text(bytes, static_cast<size_t>(n)), prefix = iface + "\n";
            if (text.rfind(prefix, 0) || text.back() != '\n') return {};
            const auto id = text.substr(prefix.size(), text.size() - prefix.size() - 1);
            return ValidProfile(id) ? id : "";
        }

        bool Inactive(NSString* name)
        {
            NSString* key = [NSString stringWithFormat:@"State:/Network/Interface/%@/Link", name];
            CFPropertyListRef value = SCDynamicStoreCopyValue(nullptr, (__bridge CFStringRef)key);
            bool inactive = false;
            if (value && CFGetTypeID(value) == CFDictionaryGetTypeID())
            {
                auto flag = CFDictionaryGetValue(static_cast<CFDictionaryRef>(value), kSCPropNetLinkActive);
                inactive = flag && CFEqual(flag, kCFBooleanFalse);
            }
            if (value) CFRelease(value);
            return inactive;
        }

        bool Saved(CWInterface* iface)
        {
            for (CWNetworkProfile* p in [[iface configuration] networkProfiles])
                if ([[p ssid] isEqualToString:CampusSSID] && [p security] == kCWSecurityNone)
                    return true;
            return false;
        }

        struct Native
        {
            const Observation::Campus& campus;
            explicit Native(const Observation::Campus& c) : campus(c) {}
            CWInterface* iface = nil;
            CWNetwork* target = nil;
            bool usedSystemJoin = false;
            std::string enrolled;
            bool samePhysical() const {
                return Observation::SamePhysicalNetwork(campus.env, Observation::ReadEnvironment());
            }
            bool stillSaved() const { return Saved(iface); }
            Detail::Link link() const
            {
                if (![iface powerOn]) return Detail::Link::PowerOff;
                auto mode = [iface interfaceMode];
                if (mode == kCWInterfaceModeNone) return Detail::Link::Detached;
                if (mode != kCWInterfaceModeStation) return Detail::Link::OtherOrUnknown;
                NSString* name = [iface ssid];
                if (name.length && ![name isEqualToString:@"<redacted>"] &&
                    ![name isEqualToString:@"<private>"])
                    return [name isEqualToString:CampusSSID] ?
                        Detail::Link::Original : Detail::Link::OtherOrUnknown;
                // During transitions a station may still have a stale SC token.
                // Require a real associated channel in addition to the token.
                if (![iface wlanChannel]) return Inactive([iface interfaceName]) ?
                    Detail::Link::Detached : Detail::Link::Settling;
                const auto profile = CurrentProfile([iface interfaceName]);
                if (!profile.empty() && !enrolled.empty())
                    return profile == enrolled ? Detail::Link::Original : Detail::Link::OtherOrUnknown;
                return Detail::Link::Settling;
            }
            const char* reason = "not-evaluated";
            bool skip(const char* why) { reason = why; return false; }
            bool prepare()
            {
                if (campus.portal != Observation::Portal::Teaching) return skip("not-teaching");
                if (campus.session != Observation::Session::Online) return skip("portal-not-online");
                if (campus.env.linkLocalOnly || campus.env.interfaceName.empty()) return skip("no-physical-link");
                if (!samePhysical()) return skip("physical-network-changed");
                NSString* dev = [NSString stringWithUTF8String:campus.env.interfaceName.c_str()];
                CWWiFiClient* client = [CWWiFiClient sharedWiFiClient];
                if (![[client interfaceNames] containsObject:dev]) return skip("not-wifi");
                iface = [client interfaceWithName:dev];
                if (![[iface interfaceName] isEqualToString:dev]) return skip("wifi-interface-changed");
                enrolled = EnrolledProfile(campus.env.interfaceName);
                if (link() != Detail::Link::Original) return skip(enrolled.empty() ?
                    "original-profile-unverified" : "not-associated-with-original-profile");
                if ([iface security] != kCWSecurityNone) return skip("wrong-wifi-security");
                if (!stillSaved()) return skip("original-profile-not-saved");
                // Only exact-SSID, open candidates. CoreWLAN retains the native
                // candidate even when the caller cannot read its raw BSSID.
                for (CWNetwork* n in [iface cachedScanResults])
                    if ([[n ssid] isEqualToString:CampusSSID] && [n supportsSecurity:kCWSecurityNone] &&
                        (!target || [n rssiValue] > [target rssiValue])) target = n;
                // A currently associated, positively identified and saved SSID
                // does not need to appear in the process's scan cache (macOS
                // may suppress that cache for a non-location-authorized app).
                // networksetup can ask the OS for that exact saved SSID.
                if (!target && access("/usr/sbin/networksetup", X_OK) != 0)
                    return skip("no-directed-join-method");
                reason = "ready";
                return true;
            }
            void waitBriefly() const { std::this_thread::sleep_for(std::chrono::milliseconds(100)); }
            void detach() { [iface disassociate]; }
            bool join() {
                if (!target) return restore();
                NSError* error = nil;
                return [iface associateToNetwork:target password:nil error:&error];
            }
            bool restore()
            {
                if (usedSystemJoin) return false;
                usedSystemJoin = true;
                // The OS command selects only the previously confirmed saved
                // open network. Supply no password or configuration options.
                const char* program = "/usr/sbin/networksetup";
                char* const args[] = {const_cast<char*>(program), const_cast<char*>("-setairportnetwork"),
                    const_cast<char*>(campus.env.interfaceName.c_str()), const_cast<char*>("SZU_WLAN"), nullptr};
                char* const env[] = {const_cast<char*>("PATH=/usr/bin:/bin:/usr/sbin:/sbin"), nullptr};
                posix_spawnattr_t attr;
                if (posix_spawnattr_init(&attr)) return false;
                posix_spawn_file_actions_t actions;
                if (posix_spawn_file_actions_init(&actions))
                { posix_spawnattr_destroy(&attr); return false; }
                pid_t child = -1;
                const bool launched = posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT) == 0 &&
                    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0 &&
                    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0) == 0 &&
                    posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0 &&
                    posix_spawn(&child, program, &actions, &attr, args, env) == 0;
                posix_spawn_file_actions_destroy(&actions);
                posix_spawnattr_destroy(&attr);
                if (!launched) return false;
                const auto until = std::chrono::steady_clock::now() + std::chrono::seconds(12);
                int status = 0;
                while (std::chrono::steady_clock::now() < until)
                {
                    const pid_t p = waitpid(child, &status, WNOHANG);
                    if (p == child)
                    {
                        if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) return false;
                        // networksetup sometimes prints an error and exits 0.
                        // Check actual association, independent of its exit code.
                        for (int i = 0; i < 20; ++i)
                        {
                            const auto state = link();
                            if (state == Detail::Link::Original) return true;
                            if (state == Detail::Link::PowerOff || state == Detail::Link::OtherOrUnknown)
                                return false;
                            waitBriefly();
                        }
                        return false;
                    }
                    if (p < 0 && errno != EINTR) return false;
                    const auto current = link();
                    if (current == Detail::Link::PowerOff || current == Detail::Link::OtherOrUnknown) break;
                    std::this_thread::sleep_for(std::chrono::milliseconds(100));
                }
                kill(child, SIGKILL);
                while (waitpid(child, &status, 0) < 0 && errno == EINTR) {}
                return false;
            }
        };
    }

    bool Ready(const Observation::Campus& campus)
    {
        @autoreleasepool { Native b{campus}; return b.prepare(); }
    }
    const char* Readiness(const Observation::Campus& campus)
    {
        @autoreleasepool { Native b{campus}; b.prepare(); return b.reason; }
    }
    Result Reassociate(const Observation::Campus& campus, const Operation::Cancelled& cancelled)
    {
        @autoreleasepool { Native b{campus}; return Detail::Perform(b, cancelled); }
    }
}
