#import "../../Runtime/Hooking.h"
#import "../Downloads/DownloadLog.h"

#import <AVFoundation/AVFoundation.h>
#import <MediaPlayer/MediaPlayer.h>
#import <UIKit/UIKit.h>

// Audio diagnostics. Turn on "Debug: On" in the log screen, then reproduce the
// problem and read the log. Everything here only writes debug lines and passes
// every call through unchanged. Nothing is written while debug logs are off.

typedef MPRemoteCommandHandlerStatus (^YTKACEAudioRemoteHandler)(MPRemoteCommandEvent *);

static IMP YTKACEAudioOrigPlay;
static IMP YTKACEAudioOrigPause;
static IMP YTKACEAudioOrigSetRate;
static IMP YTKACEAudioOrigAddTarget;
static volatile NSInteger YTKACEAudioAppState = -1;

static NSString *YTKACEAudioAppStateName(void) {
    NSInteger state = YTKACEAudioAppState;
    if (state < 0 && NSThread.isMainThread) {
        state = (NSInteger)UIApplication.sharedApplication.applicationState;
    }
    switch (state) {
        case UIApplicationStateActive: return @"active";
        case UIApplicationStateInactive: return @"inactive";
        case UIApplicationStateBackground: return @"background";
        default: return @"unknown";
    }
}

static NSString *YTKACEAudioPorts(NSArray<AVAudioSessionPortDescription *> *ports) {
    NSMutableArray<NSString *> *types = [NSMutableArray array];
    for (AVAudioSessionPortDescription *port in ports) [types addObject:port.portType];
    return types.count == 0 ? @"-" : [types componentsJoinedByString:@","];
}

static NSString *YTKACEAudioRoute(AVAudioSessionRouteDescription *route) {
    if (route == nil) return @"none";
    return [NSString stringWithFormat:@"out=[%@] in=[%@]",
        YTKACEAudioPorts(route.outputs), YTKACEAudioPorts(route.inputs)];
}

static NSString *YTKACEAudioSessionSummary(void) {
    AVAudioSession *session = AVAudioSession.sharedInstance;
    return [NSString stringWithFormat:@"category=%@ mode=%@ otherAudio=%d route=%@",
        session.category, session.mode, session.isOtherAudioPlaying,
        YTKACEAudioRoute(session.currentRoute)];
}

static NSString *YTKACEAudioRouteReason(NSUInteger reason) {
    switch (reason) {
        case 0: return @"unknown";
        case 1: return @"newDeviceAvailable";
        case 2: return @"oldDeviceUnavailable";
        case 3: return @"categoryChange";
        case 4: return @"override";
        case 6: return @"wakeFromSleep";
        case 7: return @"noSuitableRouteForCategory";
        case 8: return @"routeConfigurationChange";
        default: return [NSString stringWithFormat:@"%lu", (unsigned long)reason];
    }
}

// The few frames above the call: image name and offset, enough to tell
// YouTube, AVFoundation and MediaPlayer callers apart.
static NSString *YTKACEAudioCallers(void) {
    NSArray<NSString *> *stack = NSThread.callStackSymbols;
    NSMutableArray<NSString *> *frames = [NSMutableArray array];
    for (NSUInteger index = 2; index < stack.count && frames.count < 8; index++) {
        NSMutableArray<NSString *> *parts = [NSMutableArray array];
        for (NSString *piece in [stack[index] componentsSeparatedByString:@" "]) {
            if (piece.length != 0) [parts addObject:piece];
        }
        if (parts.count < 2) continue;
        NSString *image = parts[1];
        NSString *detail = parts.count > 3
            ? [[parts subarrayWithRange:NSMakeRange(3, parts.count - 3)] componentsJoinedByString:@" "]
            : @"";
        [frames addObject:[NSString stringWithFormat:@"%@ %@", image, detail]];
    }
    return [frames componentsJoinedByString:@" | "];
}

static void YTKACEAudioLogPlayerCall(id player, NSString *name, NSString *extra) {
    float rate = [player respondsToSelector:@selector(rate)] ? ((AVPlayer *)player).rate : -1.0f;
    YTKACEDebugLogWrite(@"audio", @"AVPlayer %@%@ rate=%.2f app=%@ from: %@",
        name, extra, rate, YTKACEAudioAppStateName(), YTKACEAudioCallers());
}

static void YTKACEAudioPlay(id self, SEL _cmd) {
    if (YTKACEDebugLogsEnabled()) YTKACEAudioLogPlayerCall(self, @"play", @"");
    ((void (*)(id, SEL))YTKACEAudioOrigPlay)(self, _cmd);
}

static void YTKACEAudioPause(id self, SEL _cmd) {
    if (YTKACEDebugLogsEnabled()) YTKACEAudioLogPlayerCall(self, @"pause", @"");
    ((void (*)(id, SEL))YTKACEAudioOrigPause)(self, _cmd);
}

static void YTKACEAudioSetRate(id self, SEL _cmd, float rate) {
    if (YTKACEDebugLogsEnabled()) {
        YTKACEAudioLogPlayerCall(self, @"setRate", [NSString stringWithFormat:@"(%.2f)", rate]);
    }
    ((void (*)(id, SEL, float))YTKACEAudioOrigSetRate)(self, _cmd, rate);
}

static NSString *YTKACEAudioCommandName(id command) {
    MPRemoteCommandCenter *center = MPRemoteCommandCenter.sharedCommandCenter;
    NSArray<NSArray *> *known = @[
        @[center.playCommand, @"play"],
        @[center.pauseCommand, @"pause"],
        @[center.stopCommand, @"stop"],
        @[center.togglePlayPauseCommand, @"togglePlayPause"],
        @[center.nextTrackCommand, @"nextTrack"],
        @[center.previousTrackCommand, @"previousTrack"],
        @[center.skipForwardCommand, @"skipForward"],
        @[center.skipBackwardCommand, @"skipBackward"],
        @[center.seekForwardCommand, @"seekForward"],
        @[center.seekBackwardCommand, @"seekBackward"],
        @[center.changePlaybackPositionCommand, @"changePlaybackPosition"],
        @[center.changePlaybackRateCommand, @"changePlaybackRate"],
    ];
    for (NSArray *pair in known) {
        if (pair[0] == command) return pair[1];
    }
    return @"other";
}

// Wraps the handler of every remote command (lock screen, Control Center,
// headphones) so each one that arrives is logged. The handler still runs
// unchanged and its result is returned as is.
static id YTKACEAudioAddTarget(id self, SEL _cmd, YTKACEAudioRemoteHandler handler) {
    if (handler == nil) {
        return ((id (*)(id, SEL, YTKACEAudioRemoteHandler))YTKACEAudioOrigAddTarget)(self, _cmd, handler);
    }
    NSString *name = YTKACEAudioCommandName(self);
    YTKACEAudioRemoteHandler wrapped = ^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
        YTKACEDebugLog(@"audio", @"remote command %@ received app=%@", name, YTKACEAudioAppStateName());
        MPRemoteCommandHandlerStatus status = handler(event);
        YTKACEDebugLog(@"audio", @"remote command %@ handled status=%ld", name, (long)status);
        return status;
    };
    return ((id (*)(id, SEL, YTKACEAudioRemoteHandler))YTKACEAudioOrigAddTarget)(self, _cmd, wrapped);
}

static void YTKACEAudioObserve(NSNotificationName name, void (^block)(NSNotification *note)) {
    [NSNotificationCenter.defaultCenter addObserverForName:name object:nil queue:nil usingBlock:block];
}

static void YTKACEAudioInstallObservers(void) {
    YTKACEAudioObserve(AVAudioSessionRouteChangeNotification, ^(NSNotification *note) {
        NSUInteger reason = [note.userInfo[AVAudioSessionRouteChangeReasonKey] unsignedIntegerValue];
        AVAudioSessionRouteDescription *previous = note.userInfo[AVAudioSessionRouteChangePreviousRouteKey];
        YTKACEDebugLog(@"audio", @"route change reason=%@ previous=%@ now: %@ app=%@",
            YTKACEAudioRouteReason(reason), YTKACEAudioRoute(previous),
            YTKACEAudioSessionSummary(), YTKACEAudioAppStateName());
    });
    YTKACEAudioObserve(AVAudioSessionInterruptionNotification, ^(NSNotification *note) {
        NSUInteger type = [note.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue];
        NSUInteger options = [note.userInfo[AVAudioSessionInterruptionOptionKey] unsignedIntegerValue];
        NSNumber *reason = note.userInfo[AVAudioSessionInterruptionReasonKey];
        YTKACEDebugLog(@"audio", @"interruption %@ options=%lu reason=%@ app=%@",
            type == AVAudioSessionInterruptionTypeBegan ? @"began" : @"ended",
            (unsigned long)options, reason != nil ? reason.stringValue : @"-",
            YTKACEAudioAppStateName());
    });
    YTKACEAudioObserve(AVAudioSessionSilenceSecondaryAudioHintNotification, ^(NSNotification *note) {
        NSUInteger type = [note.userInfo[AVAudioSessionSilenceSecondaryAudioHintTypeKey] unsignedIntegerValue];
        YTKACEDebugLog(@"audio", @"secondary audio hint %@",
            type == AVAudioSessionSilenceSecondaryAudioHintTypeBegin ? @"begin" : @"end");
    });
    YTKACEAudioObserve(AVAudioSessionMediaServicesWereResetNotification, ^(__unused NSNotification *note) {
        YTKACEDebugLog(@"audio", @"media services were reset");
    });
    NSDictionary<NSNotificationName, NSString *> *states = @{
        UIApplicationDidBecomeActiveNotification: @"didBecomeActive",
        UIApplicationWillResignActiveNotification: @"willResignActive",
        UIApplicationDidEnterBackgroundNotification: @"didEnterBackground",
        UIApplicationWillEnterForegroundNotification: @"willEnterForeground",
    };
    for (NSNotificationName name in states) {
        NSString *label = states[name];
        YTKACEAudioObserve(name, ^(__unused NSNotification *note) {
            YTKACEAudioAppState = (NSInteger)UIApplication.sharedApplication.applicationState;
            YTKACEDebugLog(@"audio", @"app %@", label);
        });
    }
}

__attribute__((constructor))
static void YTKACEInstallAudioDiagnostics(void) {
    @autoreleasepool {
        YTKACEInstallInstanceHook(@"AVPlayer", @"play", (IMP)YTKACEAudioPlay, &YTKACEAudioOrigPlay);
        YTKACEInstallInstanceHook(@"AVPlayer", @"pause", (IMP)YTKACEAudioPause, &YTKACEAudioOrigPause);
        YTKACEInstallInstanceHook(@"AVPlayer", @"setRate:", (IMP)YTKACEAudioSetRate, &YTKACEAudioOrigSetRate);
        YTKACEInstallInstanceHook(@"MPRemoteCommand", @"addTargetWithHandler:",
                                  (IMP)YTKACEAudioAddTarget, &YTKACEAudioOrigAddTarget);
        YTKACEAudioInstallObservers();
    }
}
