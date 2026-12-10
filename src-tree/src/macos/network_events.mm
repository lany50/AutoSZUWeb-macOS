#import <AppKit/AppKit.h>
#include <SystemConfiguration/SystemConfiguration.h>
#include <SystemConfiguration/CaptiveNetwork.h>
#include "wake_signal.h"
#include "file_path.h"
#include "network_observation.h"
#include "verified_auth.h"
#include <fcntl.h>
#include <mutex>
#include <sys/stat.h>
#include <unistd.h>

namespace NativeEvents
{
    namespace
    {
        SCDynamicStoreRef store = nullptr;
        CFRunLoopSourceRef source = nullptr;
        dispatch_source_t configSource = nullptr;
        id wakeObserver = nil;
        std::string configPath;
        std::mutex promptMutex;
        std::string waitingInterface;
        uint64_t promptSequence = 0;
        bool reported = false;
        bool WaitingOnUI(CFPropertyListRef state)
        {
            return state && CFGetTypeID(state) == CFDictionaryGetTypeID() &&
                CFDictionaryGetValue((CFDictionaryRef)state, CFSTR("WaitingOnUI")) == kCFBooleanTrue;
        }
        CFPropertyListRef CopyCaptiveState(const std::string& name)
        {
            auto key = CFStringCreateWithFormat(nullptr, nullptr, CFSTR("State:/Network/Interface/%s/CaptiveNetwork"), name.c_str());
            auto value = SCDynamicStoreCopyValue(nullptr, key);
            CFRelease(key);
            return value;
        }
        bool StillWaiting(const std::string& name)
        {
            auto value = CopyCaptiveState(name);
            const bool waiting = WaitingOnUI(value);
            if (value) CFRelease(value);
            return waiting;
        }
        struct Fingerprint
        {
            ino_t inode = 0; off_t size = 0; time_t seconds = 0; long nanos = 0;
            bool operator!=(const Fingerprint& b) const
            { return inode != b.inode || size != b.size || seconds != b.seconds || nanos != b.nanos; }
        } fingerprint;
        Fingerprint ReadFingerprint()
        {
            struct stat value{};
            if (stat(configPath.c_str(), &value) != 0) return {};
            return {value.st_ino, value.st_size, value.st_mtimespec.tv_sec, value.st_mtimespec.tv_nsec};
        }
        void Changed(SCDynamicStoreRef sender, CFArrayRef keys, void*)
        {
            uint32_t reasons = WakeSignal::None;
            for (NSString* key in (NSArray*)keys)
            {
                if ([key hasSuffix:@"/CaptiveNetwork"])
                {
                    NSString* interface = [[key stringByDeletingLastPathComponent] lastPathComponent];
                    CFPropertyListRef state = SCDynamicStoreCopyValue(sender, (CFStringRef)key);
                    if (NewCaptivePrompt([interface UTF8String], state, Observation::ReadEnvironment().interfaceName))
                        reasons |= WakeSignal::CaptivePrompt;
                    if (state) CFRelease(state);
                }
                else reasons |= WakeSignal::Network;
            }
            if (reasons) WakeSignal::Notify(reasons);
        }
    }
    bool NewCaptivePrompt(const std::string& interfaceName, CFPropertyListRef state,
                          const std::string& monitoredInterface)
    {
        std::lock_guard<std::mutex> lock(promptMutex);
        if (!WaitingOnUI(state))
        {
            if (waitingInterface == interfaceName) waitingInterface.clear();
            return false;
        }
        if (!interfaceName.empty() && interfaceName == monitoredInterface && interfaceName != waitingInterface)
        {
            waitingInterface = interfaceName;
            ++promptSequence;
            reported = false;
            return true;
        }
        return false;
    }
    static bool ReportIfWaiting(const Observation::Campus& campus, bool loginAccepted,
                                const Observation::InternetResult& physical, const Operation::Cancelled& stale)
    {
        if (!campus.Confirmed() || physical.cancelled) return false;
        const auto& name = campus.env.interfaceName;
        uint64_t sequence;
        {
            std::lock_guard<std::mutex> lock(promptMutex);
            if (name.empty() || waitingInterface != name || reported) return false;
            sequence = promptSequence;
        }
        if (!StillWaiting(name) || stale()) return false;
        const auto env = Observation::ReadEnvironment();
        if (!Observation::SamePhysicalNetwork(campus.env, env)) return false;
        const auto fresh = Observation::DetectCampus(env, stale);
        if (stale() || fresh.portal != campus.portal || fresh.session == Observation::Session::Offline ||
            (!loginAccepted && fresh.session != Observation::Session::Online)) return false;
        if (physical.state != Observation::Internet::Online)
        {
            const auto direct = Observation::CheckInternet(&env, 3000, false, &fresh, stale);
            if (direct.state != Observation::Internet::Online || direct.cancelled) return false;
        }
        if (!StillWaiting(name) || stale()) return false;
        {
            std::lock_guard<std::mutex> lock(promptMutex);
            if (waitingInterface != name || promptSequence != sequence || reported) return false;
            reported = true;
        }
        auto interface = CFStringCreateWithCString(nullptr, name.c_str(), kCFStringEncodingUTF8);
        if (!interface) return false;
        const bool accepted = CNMarkPortalOnline(interface);
        CFRelease(interface);
        return accepted;
    }
    bool ReportPortalRecovery(const Observation::Campus& campus, const Auth::Verified& verified,
                              const Operation::Cancelled& stale)
    {
        if ((!verified.auth.ok && !verified.auth.alreadyOnline) || verified.auth.failure != Auth::Failure::None ||
            verified.restoreFailed || verified.sessionUncertain || !verified.Recovered() || verified.current.cancelled)
            return false;
        return ReportIfWaiting(campus, verified.auth.ok, verified.direct, stale);
    }
    bool ReportOnlineSession(const Observation::Campus& campus, const Observation::InternetResult& current,
                             const Observation::InternetResult& direct, const Operation::Cancelled& stale)
    {
        if (campus.session != Observation::Session::Online || current.cancelled ||
            current.state != Observation::Internet::Online) return false;
        return ReportIfWaiting(campus, false, direct, stale);
    }
    bool Start()
    {
        static bool started = false;
        if (started) return store && source && configSource;
        started = true;
        store = SCDynamicStoreCreate(nullptr, CFSTR("AutoSZUWeb Events"), Changed, nullptr);
        if (store)
        {
            const void* keys[] = {CFSTR("State:/Network/Global/IPv4"), CFSTR("State:/Network/Global/DNS")};
            const void* patterns[] = {CFSTR("State:/Network/Service/.*/IPv4"), CFSTR("State:/Network/Service/.*/DNS"),
                CFSTR("State:/Network/Interface/en[0-9]+/CaptiveNetwork")};
            auto keyArray = CFArrayCreate(nullptr, keys, 2, &kCFTypeArrayCallBacks);
            auto patternArray = CFArrayCreate(nullptr, patterns, 3, &kCFTypeArrayCallBacks);
            if (SCDynamicStoreSetNotificationKeys(store, keyArray, patternArray))
                source = SCDynamicStoreCreateRunLoopSource(nullptr, store, 0);
            CFRelease(keyArray); CFRelease(patternArray);
            if (source)
            {
                CFRunLoopAddSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
                const auto name = Observation::ReadEnvironment().interfaceName;
                if (!name.empty())
                {
                    auto state = CopyCaptiveState(name);
                    if (NewCaptivePrompt(name, state, name)) WakeSignal::Notify(WakeSignal::CaptivePrompt);
                    if (state) CFRelease(state);
                }
            }
        }
        wakeObserver = [[[NSWorkspace sharedWorkspace] notificationCenter]
            addObserverForName:NSWorkspaceDidWakeNotification object:nil queue:[NSOperationQueue mainQueue]
            usingBlock:^(NSNotification* notification) {
                (void)notification; WakeSignal::Notify(WakeSignal::Wake);
            }];
        const auto path = GetConfigPath();
        configPath = path.string(); fingerprint = ReadFingerprint();
        const int fd = open(path.parent_path().c_str(), O_EVTONLY | O_CLOEXEC);
        if (fd >= 0)
        {
            configSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_VNODE, fd,
                DISPATCH_VNODE_WRITE | DISPATCH_VNODE_RENAME | DISPATCH_VNODE_DELETE, dispatch_get_main_queue());
            if (configSource)
            {
                dispatch_source_set_event_handler(configSource, ^{
                    const auto next = ReadFingerprint();
                    if (next != fingerprint)
                    { fingerprint = next; WakeSignal::Notify(WakeSignal::Settings); }
                });
                dispatch_source_set_cancel_handler(configSource, ^{ close(fd); });
                dispatch_resume(configSource);
            }
            else close(fd);
        }
        return source && configSource && wakeObserver;
    }
}
