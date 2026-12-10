// Companion executable for probe_update.py. Never run as the reservation assistant.
#import <AppKit/AppKit.h>
#import <Sparkle/Sparkle.h>

@interface AppcastProbe : NSObject <SPUUpdaterDelegate>
@property BOOL validated;
@property BOOL sawAppcast;
@property BOOL latest;
@property BOOL completed;
@property NSUInteger itemCount;
@property (copy) NSString *candidate;
@property (copy) NSString *candidateVersion;
@property (copy) NSString *failure;
@end

@implementation AppcastProbe
- (BOOL)updater:(SPUUpdater *)updater mayPerformUpdateCheck:(SPUUpdateCheck)kind error:(NSError **)error {
    return kind == SPUUpdateCheckUpdateInformation;
}
- (void)updater:(SPUUpdater *)updater didFinishLoadingAppcast:(SUAppcast *)appcast {
    self.sawAppcast = YES;
    self.validated = appcast.signingValidationStatus == SPUAppcastSigningValidationStatusSucceeded;
    self.itemCount = appcast.items.count;
}
- (void)updater:(SPUUpdater *)updater didFindValidUpdate:(SUAppcastItem *)item {
    self.candidate = item.versionString;
    self.candidateVersion = item.displayVersionString;
}
- (void)updaterDidNotFindUpdate:(SPUUpdater *)updater error:(NSError *)error {
    NSNumber *reason = error.userInfo[SPUNoUpdateFoundReasonKey];
    SUAppcastItem *last = error.userInfo[SPULatestAppcastItemFoundKey];
    self.latest = last != nil && reason != nil && reason.integerValue == SPUNoUpdateFoundReasonOnLatestVersion;
    if (self.latest) {
        self.candidate = last.versionString;
        self.candidateVersion = last.displayVersionString;
    } else {
        self.failure = [NSString stringWithFormat:@"No applicable release (reason %@)", reason];
    }
}
- (void)updater:(SPUUpdater *)updater didFinishUpdateCycleForUpdateCheck:(SPUUpdateCheck)kind error:(NSError *)error {
    if (kind != SPUUpdateCheckUpdateInformation) {
        self.failure = @"Wrong Sparkle update check type";
    } else if (error && !(self.latest && [error.domain isEqual:SUSparkleErrorDomain] && error.code == SUNoUpdateError)) {
        self.failure = [NSString stringWithFormat:@"%@/%ld: %@", error.domain, (long)error.code, error.localizedDescription];
    }
    self.completed = YES;
}
@end

int main(void) {
    @autoreleasepool {
        NSBundle *host = NSBundle.mainBundle;
        if (![host.bundleIdentifier hasPrefix:@"local.szu.feedprobe."] ||
            ![[host objectForInfoDictionaryKey:@"SUDefaultsDomain"] isEqual:[host.bundleIdentifier stringByAppendingString:@".settings"]]) { return 2; }
        [NSApplication.sharedApplication setActivationPolicy:NSApplicationActivationPolicyProhibited];
        AppcastProbe *probe = [AppcastProbe new];
        SPUStandardUserDriver *driver = [[SPUStandardUserDriver alloc] initWithHostBundle:host delegate:nil];
        SPUUpdater *updater __attribute__((objc_precise_lifetime)) =
            [[SPUUpdater alloc] initWithHostBundle:host applicationBundle:host userDriver:driver delegate:probe];
        NSError *error = nil;
        if (![updater startUpdater:&error]) {
            fprintf(stderr, "Sparkle startup failed: %s\n", error.localizedDescription.UTF8String);
            return 1;
        }
        [updater checkForUpdateInformation];
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:60];
        while (!probe.completed && deadline.timeIntervalSinceNow > 0) {
            @autoreleasepool {
                [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
            }
        }
        BOOL ok = probe.completed && probe.sawAppcast && probe.validated && probe.itemCount > 0 && probe.candidate != nil && !probe.failure;
        NSDictionary *result = @{
            @"result": ok ? (probe.latest ? @"current" : @"update-available") : @"error",
            @"feedSignatureVerifiedBySparkle": @(probe.validated),
            @"feedItemCount": @(probe.itemCount),
            @"clientBuild": [host objectForInfoDictionaryKey:@"CFBundleVersion"],
            @"feed": [host objectForInfoDictionaryKey:@"SUFeedURL"],
            @"releaseBuild": probe.candidate ?: NSNull.null,
            @"releaseVersion": probe.candidateVersion ?: NSNull.null,
            @"error": probe.failure ?: (probe.completed ? NSNull.null : @"Timed out")
        };
        NSData *json = [NSJSONSerialization dataWithJSONObject:result options:(NSJSONWritingSortedKeys | NSJSONWritingWithoutEscapingSlashes) error:nil];
        fwrite(json.bytes, 1, json.length, stdout);
        fputs("\n", stdout);
        return ok ? 0 : 1;
    }
}
