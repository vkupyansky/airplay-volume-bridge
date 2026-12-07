#import <AppKit/AppKit.h>
#include <CoreAudio/CoreAudio.h>
#include <IOKit/hidsystem/IOLLEvent.h>
#include <IOKit/hidsystem/ev_keymap.h>
#include <os/log.h>
#include <stdio.h>

#include "system_volume.h"
#include "volume_keys.h"

static const AudioObjectPropertyAddress device_list = {
    .mSelector = kAudioHardwarePropertyDevices,
    .mScope = kAudioObjectPropertyScopeGlobal,
    .mElement = kAudioObjectPropertyElementMain,
};

static const AudioObjectPropertyAddress default_output = {
    .mSelector = kAudioHardwarePropertyDefaultOutputDevice,
    .mScope = kAudioObjectPropertyScopeGlobal,
    .mElement = kAudioObjectPropertyElementMain,
};

static AudioDeviceID device_for_uid(NSString *name) {
    const AudioObjectPropertyAddress property = {
        .mSelector = kAudioHardwarePropertyTranslateUIDToDevice,
        .mScope = kAudioObjectPropertyScopeGlobal,
        .mElement = kAudioObjectPropertyElementMain,
    };
    CFStringRef uid = (__bridge CFStringRef)name;
    AudioDeviceID device = kAudioObjectUnknown;
    UInt32 size = (UInt32)sizeof(device);
    const OSStatus status = AudioObjectGetPropertyData(kAudioObjectSystemObject,
        &property, (UInt32)sizeof(uid), &uid, &size, &device);
    return status == noErr ? device : kAudioObjectUnknown;
}

@interface OutputRoute : NSObject
@property (nonatomic, copy) NSString *groupUID;
@property (nonatomic, copy) NSString *jackUID;
@property (nonatomic, copy) NSString *speakersUID;
@property (nonatomic) BOOL knewJack;
@property (nonatomic) BOOL jackConnected;
@property (nonatomic) NSUInteger revision;
- (void)reconcile;
- (void)deviceListChanged;
@end

@implementation OutputRoute
- (void)reconcile {
    const AudioDeviceID jack = device_for_uid(self.jackUID);
    const AudioDeviceID group = device_for_uid(self.groupUID);
    const AudioDeviceID speakers = device_for_uid(self.speakersUID);
    const BOOL connected = jack != kAudioObjectUnknown;
    const BOOL justConnected = connected && (!self.knewJack || !self.jackConnected);
    self.knewJack = YES;
    self.jackConnected = connected;
    AudioDeviceID current = kAudioObjectUnknown;
    UInt32 size = (UInt32)sizeof(current);
    if (group == kAudioObjectUnknown || speakers == kAudioObjectUnknown ||
        AudioObjectGetPropertyData(kAudioObjectSystemObject, &default_output,
                                   0, NULL, &size, &current) != noErr) {
        return;
    }

    AudioDeviceID next = current;
    if (!connected && current == group) {
        next = speakers;
    } else if (justConnected && (current == speakers || current == jack)) {
        next = group;
    }
    if (next != current &&
        AudioObjectSetPropertyData(kAudioObjectSystemObject, &default_output, 0, NULL,
                                   (UInt32)sizeof(next), &next) != noErr) {
        os_log_error(OS_LOG_DEFAULT, "Не удалось переключить аудиовыход сабвуфера");
    }
}

- (void)deviceListChanged {
    const NSUInteger revision = ++self.revision;
    if (device_for_uid(self.jackUID) == kAudioObjectUnknown) {
        [self reconcile];
        return;
    }
    // macOS may briefly choose the newly connected jack before both outputs are ready.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 120 * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
        if (self.revision == revision) { [self reconcile]; }
    });
}
@end

@interface VolumeIndicator : NSObject
@property (nonatomic, strong) NSPanel *panel;
@property (nonatomic, strong) NSProgressIndicator *bar;
@property (nonatomic, strong) NSTextField *label;
@property (nonatomic) NSUInteger revision;
- (void)showVolume:(double)volume muted:(BOOL)muted;
@end

@implementation VolumeIndicator
- (instancetype)init {
    self = [super init];
    if (self == nil) { return nil; }
    const NSRect frame = NSMakeRect(0, 0, 184, 40);
    self.panel = [[NSPanel alloc] initWithContentRect:frame
        styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
        backing:NSBackingStoreBuffered defer:NO];
    self.panel.opaque = NO;
    self.panel.backgroundColor = NSColor.clearColor;
    self.panel.ignoresMouseEvents = YES;
    self.panel.level = NSStatusWindowLevel;
    self.panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                    NSWindowCollectionBehaviorFullScreenAuxiliary |
                                    NSWindowCollectionBehaviorIgnoresCycle;
    NSVisualEffectView *surface = [[NSVisualEffectView alloc] initWithFrame:frame];
    surface.material = NSVisualEffectMaterialHUDWindow;
    surface.state = NSVisualEffectStateActive;
    surface.wantsLayer = YES;
    surface.layer.cornerRadius = 12;
    surface.layer.masksToBounds = YES;
    self.panel.contentView = surface;
    self.bar = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(14, 14, 106, 12)];
    self.bar.style = NSProgressIndicatorStyleBar;
    self.bar.indeterminate = NO;
    self.bar.maxValue = 1.0;
    [surface addSubview:self.bar];
    self.label = [NSTextField labelWithString:@""];
    self.label.frame = NSMakeRect(125, 12, 46, 16);
    self.label.alignment = NSTextAlignmentRight;
    self.label.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightMedium];
    [surface addSubview:self.label];
    return self;
}

- (void)showVolume:(double)volume muted:(BOOL)muted {
    NSScreen *screen = NSScreen.mainScreen;
    for (NSScreen *candidate in NSScreen.screens) {
        if (NSPointInRect(NSEvent.mouseLocation, candidate.frame)) {
            screen = candidate;
            break;
        }
    }
    if (screen == nil) { return; }
    const NSRect area = screen.visibleFrame;
    [self.panel setFrameOrigin:NSMakePoint(NSMidX(area) - NSWidth(self.panel.frame) / 2.0,
                                          NSMinY(area) + 52)];
    self.label.stringValue = muted ? @"Mute" : [NSString stringWithFormat:@"%.0f%%", volume * 100.0];
    self.bar.doubleValue = muted ? 0.0 : volume;
    self.panel.alphaValue = 1.0;
    [self.panel orderFrontRegardless];
    const NSUInteger revision = ++self.revision;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (self.revision != revision) { return; }
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *animation) {
            animation.duration = 0.18;
            self.panel.animator.alphaValue = 0.0;
        } completionHandler:^{
            if (self.revision == revision) { [self.panel orderOut:nil]; }
        }];
    });
}
@end

typedef struct {
    CFStringRef device_uid;
    CFMachPortRef tap;
    VolumeIndicator *indicator;
} VolumeKeys;

static CFStringRef output_uid(AudioDeviceID device) {
    const AudioObjectPropertyAddress property = {
        .mSelector = kAudioDevicePropertyDeviceUID,
        .mScope = kAudioObjectPropertyScopeGlobal,
        .mElement = kAudioObjectPropertyElementMain,
    };
    CFStringRef uid = NULL;
    UInt32 size = (UInt32)sizeof(uid);
    if (AudioObjectGetPropertyData(device, &property, 0, NULL, &size, &uid) != noErr ||
        uid == NULL) {
        return NULL;
    }
    return uid;
}

static bool matching_output(AudioDeviceID device, CFStringRef target) {
    CFStringRef uid = output_uid(device);
    if (uid == NULL) {
        return false;
    }
    const bool match = CFEqual(uid, target);
    CFRelease(uid);
    return match;
}

static VolumeValue volume_request(const SystemVolumeState *state, unsigned int key) {
    const double step = 1.0 / 16.0;
    if (key == NX_KEYTYPE_MUTE) {
        const double volume = state->muted ? fmax(state->volume, step) : state->volume;
        return (VolumeValue){.volume = volume, .muted = !state->muted};
    }
    if (key == NX_KEYTYPE_SOUND_UP) {
        const double volume = state->muted ? fmax(state->volume, step)
                                           : fmin(state->volume + step, 1.0);
        return (VolumeValue){.volume = volume, .muted = false};
    }
    const double volume = fmax(state->volume - step, 0.0);
    return (VolumeValue){.volume = volume, .muted = state->muted || volume == 0.0};
}

static CGEventRef volume_event(CGEventTapProxy proxy, CGEventType type,
                               CGEventRef event, void *context) {
    (void)proxy;
    const VolumeKeys *keys = context;
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        CGEventTapEnable(keys->tap, true);
        return event;
    }
    if (type != NX_SYSDEFINED) {
        return event;
    }
    @autoreleasepool {
        NSEvent *native_event = [NSEvent eventWithCGEvent:event];
        if (native_event.type != NSEventTypeSystemDefined ||
            native_event.subtype != NX_SUBTYPE_AUX_CONTROL_BUTTONS) {
            return event;
        }
        const unsigned int data = (unsigned int)native_event.data1;
        const unsigned int key = data >> 16;
        if (key != NX_KEYTYPE_SOUND_UP && key != NX_KEYTYPE_SOUND_DOWN && key != NX_KEYTYPE_MUTE) {
            return event;
        }
        SystemVolumeState state = {0};
        if (system_volume_read_group(&state) != 0 ||
            !matching_output(state.device_id, keys->device_uid)) {
            return event;
        }
        const unsigned int key_state = (data >> 8) & 0xffU;
        if (key_state == NX_KEYUP ||
            (key_state == NX_KEYDOWN && key == NX_KEYTYPE_MUTE && (data & 1U) != 0)) {
            return NULL;
        }
        if (key_state != NX_KEYDOWN) {
            return event;
        }
        const VolumeValue request = volume_request(&state, key);
        SystemVolumeState actual = {0};
        if (system_volume_apply_group(&request, state.device_id, &actual) != 0) {
            fprintf(stderr, "%s\n", system_volume_error());
            return event;
        }
        [keys->indicator showVolume:actual.volume muted:actual.muted];
        return NULL;
    }
}

int volume_keys_request_access(void) {
    if (CGPreflightListenEventAccess() || CGRequestListenEventAccess()) {
        return 0;
    }
    fputs("Разреши мониторинг ввода для обработчика громкости в настройках macOS\n", stderr);
    return 1;
}

int volume_keys_watch(const char *device_uid, const char *jack_uid, const char *speakers_uid) {
    VolumeKeys keys = {0};
    if (device_uid == NULL) {
        SystemVolumeState state = {0};
        if (system_volume_read_group(&state) != 0) {
            fprintf(stderr, "%s\n", system_volume_error());
            return 1;
        }
        keys.device_uid = output_uid(state.device_id);
    } else {
        keys.device_uid = CFStringCreateWithCString(NULL, device_uid, kCFStringEncodingUTF8);
    }
    if (keys.device_uid == NULL || CFStringGetLength(keys.device_uid) == 0) {
        if (keys.device_uid != NULL) {
            CFRelease(keys.device_uid);
        }
        fputs("Укажи UID объединённого аудиовыхода\n", stderr);
        return 2;
    }
    [NSApplication.sharedApplication setActivationPolicy:NSApplicationActivationPolicyAccessory];
    OutputRoute *route = nil;
    AudioObjectPropertyListenerBlock listener = nil;
    if (jack_uid != NULL) {
        route = [[OutputRoute alloc] init];
        route.groupUID = (__bridge NSString *)keys.device_uid;
        route.jackUID = [NSString stringWithUTF8String:jack_uid];
        route.speakersUID = [NSString stringWithUTF8String:speakers_uid];
        if (route.jackUID.length == 0 || route.speakersUID.length == 0) {
            CFRelease(keys.device_uid);
            return 2;
        }
        listener = ^(UInt32 count, const AudioObjectPropertyAddress *properties) {
            (void)count;
            (void)properties;
            [route deviceListChanged];
        };
        if (AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject, &device_list,
                                               dispatch_get_main_queue(), listener) != noErr) {
            CFRelease(keys.device_uid);
            fputs("Не удалось отследить подключение кабеля\n", stderr);
            return 1;
        }
        [route reconcile];
    }

    keys.tap = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault,
                                CGEventMaskBit(NX_SYSDEFINED), volume_event, &keys);
    CFRunLoopSourceRef source = keys.tap == NULL ? NULL :
                                CFMachPortCreateRunLoopSource(NULL, keys.tap, 0);
    if (source != NULL) {
        keys.indicator = [[VolumeIndicator alloc] init];
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, kCFRunLoopCommonModes);
        CGEventTapEnable(keys.tap, true);
        puts("Клавиши громкости подключены для выбранного объединённого выхода.");
        fflush(stdout);
    } else {
        os_log_error(OS_LOG_DEFAULT, "Клавиши громкости недоступны: проверь разрешения macOS");
    }
    if (source != NULL || route != nil) { [NSApplication.sharedApplication run]; }
    if (listener != nil) {
        (void)AudioObjectRemovePropertyListenerBlock(kAudioObjectSystemObject, &device_list,
                                                   dispatch_get_main_queue(), listener);
    }
    if (source != NULL) {
        CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, kCFRunLoopCommonModes);
        CFRelease(source);
    }
    if (keys.tap != NULL) {
        CFMachPortInvalidate(keys.tap);
        CFRelease(keys.tap);
    }
    CFRelease(keys.device_uid);
    return source != NULL || route != nil ? 0 : 1;
}
