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
#include <optional>
#include <poll.h>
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
                if (token && CFGetTypeID(token) == CFStringGetTypeID() &&
                    !CFStringGetCString(static_cast<CFStringRef>(token), buf, sizeof(buf), kCFStringEncodingASCII))
                    buf[0] = '\0';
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

        std::optional<bool> StateFlag(NSString* name, NSString* entity, CFStringRef field)
        {
            NSString* key = [NSString stringWithFormat:@"State:/Network/Interface/%@/%@", name, entity];
            CFPropertyListRef value = SCDynamicStoreCopyValue(nullptr, (__bridge CFStringRef)key);
            std::optional<bool> result;
            if (value && CFGetTypeID(value) == CFDictionaryGetTypeID())
            {
                auto flag = CFDictionaryGetValue(static_cast<CFDictionaryRef>(value), field);
                if (flag && CFGetTypeID(flag) == CFBooleanGetTypeID())
                    result = CFBooleanGetValue(static_cast<CFBooleanRef>(flag));
            }
            if (value) CFRelease(value);
            return result;
        }

        bool VisibleSSID(NSString* name)
        {
            return name.length && ![name isEqualToString:@"<redacted>"] &&
                ![name isEqualToString:@"<private>"];
        }

        // On macOS without Location permission, airportd redacts SSIDs from
        // CWNetworkProfile entries for non-Apple processes, while keeping
        // security types intact. networksetup (Apple-signed) can still read
        // the saved SSID list directly. Run it bounded and match exact lines.
        bool SavedViaNetworkSetup(NSString* dev)
        {
            if (!dev.length || access("/usr/sbin/networksetup", X_OK) != 0) return false;
            int pipefd[2] = {-1, -1};
            if (pipe(pipefd) != 0) return false;
            fcntl(pipefd[0], F_SETFD, FD_CLOEXEC);
            fcntl(pipefd[1], F_SETFD, FD_CLOEXEC);
            fcntl(pipefd[0], F_SETFL, O_NONBLOCK);
            const char* program = "/usr/sbin/networksetup";
            char* const args[] = {const_cast<char*>(program),
                const_cast<char*>("-listpreferredwirelessnetworks"),
                const_cast<char*>([dev UTF8String]), nullptr};
            char* const env[] = {const_cast<char*>("PATH=/usr/bin:/bin:/usr/sbin:/sbin"), nullptr};
            posix_spawnattr_t attr;
            if (posix_spawnattr_init(&attr))
            {
                close(pipefd[0]);
                close(pipefd[1]);
                return false;
            }
            posix_spawn_file_actions_t actions;
            if (posix_spawn_file_actions_init(&actions))
            {
                posix_spawnattr_destroy(&attr);
                close(pipefd[0]);
                close(pipefd[1]);
                return false;
            }
            pid_t child = -1;
            const bool launched =
                posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT) == 0 &&
                posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0 &&
                posix_spawn_file_actions_adddup2(&actions, pipefd[1], STDOUT_FILENO) == 0 &&
                posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0 &&
                posix_spawn(&child, program, &actions, &attr, args, env) == 0;
            posix_spawn_file_actions_destroy(&actions);
            posix_spawnattr_destroy(&attr);
            close(pipefd[1]);
            if (!launched)
            {
                close(pipefd[0]);
                return false;
            }
            std::string output;
            constexpr size_t MaxBytes = 64 * 1024;
            const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(2);
            bool eof = false;
            bool overflow = false;
            char buf[4096];
            while (!eof && !overflow)
            {
                const auto now = std::chrono::steady_clock::now();
                if (now >= deadline) break;
                const auto remainMs = std::max<int>(1, static_cast<int>(
                    std::chrono::duration_cast<std::chrono::milliseconds>(deadline - now).count()));
                struct pollfd pfd { pipefd[0], POLLIN, 0 };
                const int pr = poll(&pfd, 1, std::min(remainMs, 100));
                if (pr > 0)
                {
                    for (;;)
                    {
                        const ssize_t n = read(pipefd[0], buf, sizeof(buf));
                        if (n > 0)
                        {
                            if (output.size() + static_cast<size_t>(n) > MaxBytes)
                            {
                                overflow = true;
                                break;
                            }
                            output.append(buf, static_cast<size_t>(n));
                        }
                        else if (n == 0)
                        {
                            eof = true;
                            break;
                        }
                        else if (errno == EINTR) continue;
                        else break;
                    }
                }
                else if (pr < 0 && errno != EINTR) break;
            }
            close(pipefd[0]);
            int status = 0;
            bool exited = false;
            while (std::chrono::steady_clock::now() < deadline)
            {
                const pid_t p = waitpid(child, &status, WNOHANG);
                if (p == child) { exited = true; break; }
                if (p < 0 && errno != EINTR) break;
                std::this_thread::sleep_for(std::chrono::milliseconds(10));
            }
            if (!exited)
            {
                kill(child, SIGKILL);
                while (waitpid(child, &status, 0) < 0 && errno == EINTR) {}
                return false;
            }
            if (overflow || !eof || !WIFEXITED(status) || WEXITSTATUS(status) != 0) return false;
            return Detail::SavedSSIDInPreferredList(output, [CampusSSID UTF8String]);
        }

        bool Saved(CWInterface* iface)
        {
            NSOrderedSet<CWNetworkProfile*>* profiles = [[iface configuration] networkProfiles];
            if (!profiles) return false;
            bool sawRedactedOpen = false;
            for (CWNetworkProfile* p in profiles)
            {
                NSString* name = [p ssid];
                if (VisibleSSID(name))
                {
                    if ([name isEqualToString:CampusSSID])
                        return [p security] == kCWSecurityNone;
                }
                else if ([p security] == kCWSecurityNone)
                {
                    sawRedactedOpen = true;
                }
            }
            return sawRedactedOpen && SavedViaNetworkSetup([iface interfaceName]);
        }

        // Called with a verified CoreWLAN interface. Keep ambiguous observations
        // distinct from a positively identified replacement network.
        Detail::Link Association(CWInterface* iface, const std::string& enrolled)
        {
            using L = Detail::Link;
            NSString* dev = [iface interfaceName];
            if (!iface || !dev.length) return L::Settling;
            if (![iface powerOn])
            {
                // CoreWLAN also returns NO on read error. A transient failure
                // should not cancel follow-up checks on a healthy radio.
                return StateFlag(dev, @"AirPort", CFSTR("Power Status")) == false ?
                    L::PowerOff : L::Settling;
            }
            const auto mode = [iface interfaceMode];
            const auto active = StateFlag(dev, @"Link", kSCPropNetLinkActive);
            if (mode == kCWInterfaceModeNone)
                return active == false ? L::Detached : L::Settling;
            if (mode != kCWInterfaceModeStation) return L::OtherOrUnknown;
            if (![iface wlanChannel]) return active == false ? L::Detached : L::Settling;
            if (active == false || StateFlag(dev, @"AirPort", CFSTR("Busy")) == true)
                return L::Settling;
            auto name = [iface ssid];
            const bool visible = name.length && ![name isEqualToString:@"<redacted>"] &&
                ![name isEqualToString:@"<private>"];
            const auto security = [iface security];
            if (security == kCWSecurityUnknown) return L::Settling;
            if (visible && ![name isEqualToString:CampusSSID]) return L::Other;
            const auto profile = enrolled.empty() ? std::string{} : CurrentProfile(dev);
            if (!profile.empty() && profile != enrolled)
                return !visible && active == true ? L::Other : L::Settling;
            if (!visible && profile.empty()) return L::Settling;
            return security == kCWSecurityNone ? L::Original : L::Other;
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
                if (![iface wlanChannel]) return StateFlag([iface interfaceName], @"Link", kSCPropNetLinkActive) == false ?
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

    Detail::Link CurrentLink(const std::string& originalInterface)
    {
        @autoreleasepool {
            CWWiFiClient* client = [CWWiFiClient sharedWiFiClient];
            NSArray<NSString*>* devices = [client interfaceNames];
            NSString* dev = originalInterface.empty() ?
                (devices.count == 1 ? devices.firstObject : nil) :
                [NSString stringWithUTF8String:originalInterface.c_str()];
            if (!dev.length || ![devices containsObject:dev]) return Detail::Link::Settling;
            auto iface = [client interfaceWithName:dev];
            if (![[iface interfaceName] isEqualToString:dev]) return Detail::Link::Settling;
            auto link = Association(iface, EnrolledProfile([dev UTF8String]));
            if (link == Detail::Link::Original && !Saved(iface)) return Detail::Link::Settling;
            return link;
        }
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
