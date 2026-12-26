#import <AVFoundation/AVFoundation.h>
#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <Foundation/Foundation.h>
#import <ServiceManagement/ServiceManagement.h>
#include <math.h>
#include <stdint.h>

enum { VOICES = 10 };

static AVAudioEngine *g_engine;
static AVAudioPlayerNode *g_players[VOICES];
static AVAudioUnitVarispeed *g_speeds[VOICES];
static AVAudioMixerNode *g_mixers[VOICES];
static NSMutableDictionary<NSString *, AVAudioPCMBuffer *> *g_sounds;
static int g_next_voice;
static int g_sound_session;

/// Loads every wav in `dir` and starts the engine, so the first click is already instant.
int32_t splatter_mac_sound_open(const uint8_t *dir, size_t dir_len) {
    @autoreleasepool {
        g_sound_session++;
        if (g_engine) {
            return [g_engine startAndReturnError:nil] ? 0 : -3;
        }
        NSString *root = [[[NSString alloc] initWithBytes:dir length:dir_len encoding:NSUTF8StringEncoding] autorelease];
        if (!root) {
            return -1;
        }
        AVAudioFormat *format = nil;
        g_sounds = [NSMutableDictionary new];
        for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:root error:nil]) {
            if (![name.pathExtension isEqualToString:@"wav"]) {
                continue;
            }
            NSURL *url = [NSURL fileURLWithPath:[root stringByAppendingPathComponent:name]];
            AVAudioFile *file = [[[AVAudioFile alloc] initForReading:url error:nil] autorelease];
            if (!file || file.length <= 0 || (format && ![format isEqual:file.processingFormat])) {
                continue;
            }
            AVAudioPCMBuffer *buffer = [[[AVAudioPCMBuffer alloc] initWithPCMFormat:file.processingFormat
                                                                     frameCapacity:(AVAudioFrameCount)file.length] autorelease];
            if (buffer && [file readIntoBuffer:buffer error:nil]) {
                format = file.processingFormat;
                g_sounds[name.stringByDeletingPathExtension] = buffer;
            }
        }
        if (!format) {
            [g_sounds release];
            g_sounds = nil;
            return -2;
        }
        g_engine = [AVAudioEngine new];
        for (int i = 0; i < VOICES; i++) {
            g_players[i] = [AVAudioPlayerNode new];
            g_speeds[i] = [AVAudioUnitVarispeed new];
            [g_engine attachNode:g_players[i]];
            [g_engine attachNode:g_speeds[i]];
            g_mixers[i] = [AVAudioMixerNode new];
            [g_engine attachNode:g_mixers[i]];
            [g_engine connect:g_players[i] to:g_speeds[i] format:format];
            [g_engine connect:g_speeds[i] to:g_mixers[i] format:format];
            [g_engine connect:g_mixers[i] to:g_engine.mainMixerNode format:nil];
        }
        return [g_engine startAndReturnError:nil] ? 0 : -3;
    }
}

/// Plays one sound. `rate` shifts speed and pitch together, `pan` runs from -1 (left) to 1 (right).
int32_t splatter_mac_sound_play(const uint8_t *name, size_t name_len, double volume, double rate, double pan) {
    @autoreleasepool {
        NSString *key = [[[NSString alloc] initWithBytes:name length:name_len encoding:NSUTF8StringEncoding] autorelease];
        AVAudioPCMBuffer *buffer = key ? g_sounds[key] : nil;
        if (!buffer || !g_engine || !isfinite(volume) || !isfinite(rate) || !isfinite(pan)) {
            return -1;
        }
        // Plugging in headphones stops the engine.
        if (!g_engine.isRunning && ![g_engine startAndReturnError:nil]) {
            return -2;
        }
        int voice = g_next_voice;
        g_next_voice = (g_next_voice + 1) % VOICES;
        AVAudioPlayerNode *player = g_players[voice];
        g_speeds[voice].rate = (float)fmin(4.0, fmax(0.25, rate));
        g_mixers[voice].outputVolume = (float)fmin(1.0, fmax(0.0, volume));
        g_mixers[voice].pan = (float)fmin(1.0, fmax(-1.0, pan));
        [player scheduleBuffer:buffer atTime:nil options:AVAudioPlayerNodeBufferInterrupts completionHandler:nil];
        [player play];
        return 0;
    }
}

/// Releases the audio device once the last sound has rung out.
int32_t splatter_mac_sound_close(void) {
    int session = g_sound_session;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (session == g_sound_session) {
            [g_engine stop];
        }
    });
    return 0;
}

/// Whether macOS itself has this shortcut switched on. `mods` uses Carbon's modifier bits.
int32_t splatter_mac_system_hotkey_on(int32_t key_code, int32_t mods) {
    CFArrayRef keys = NULL;
    if (CopySymbolicHotKeys(&keys) != noErr || !keys) {
        return 0;
    }
    int32_t on = 0;
    for (NSDictionary *key in (NSArray *)keys) {
        if ([key[(NSString *)kHISymbolicHotKeyEnabled] boolValue] &&
            [key[(NSString *)kHISymbolicHotKeyCode] intValue] == key_code &&
            [key[(NSString *)kHISymbolicHotKeyModifiers] intValue] == mods) {
            on = 1;
            break;
        }
    }
    CFRelease(keys);
    return on;
}

static void open_spotlight_page(NSRunningApplication *old, int tries) {
    if (old && !old.terminated && tries > 0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            open_spotlight_page(old, tries - 1);
        });
        return;
    }
    NSString *link = @"x-apple.systempreferences:com.apple.Keyboard-Settings.extension?Spotlight";
    [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:link]];
}

/// Opens Spotlight's own shortcuts in System Settings.
/// System Settings ignores the link while another shortcuts page is up, so it starts afresh.
void splatter_mac_open_spotlight_settings(void) {
    @autoreleasepool {
        NSRunningApplication *old =
            [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.systempreferences"].firstObject;
        [old terminate];
        open_spotlight_page(old, 40);
    }
}

int32_t splatter_mac_login_enabled(void) {
    if (@available(macOS 13.0, *)) {
        return SMAppService.mainAppService.status == SMAppServiceStatusEnabled ? 1 : 0;
    }
    return 0;
}

/// Returns 1 when macOS now reports the wanted state, 2 when approval in Login Items is needed, 0 otherwise.
int32_t splatter_mac_login_set(int32_t on) {
    @autoreleasepool {
        if (@available(macOS 13.0, *)) {
            SMAppService *app = SMAppService.mainAppService;
            if (on) {
                [app registerAndReturnError:nil];
                if (app.status == SMAppServiceStatusEnabled) {
                    return 1;
                }
                if (app.status == SMAppServiceStatusRequiresApproval) {
                    return 2;
                }
                return 0;
            } else {
                [app unregisterAndReturnError:nil];
                return app.status != SMAppServiceStatusEnabled ? 1 : 0;
            }
        }
        return 0;
    }
}

void splatter_mac_open_login_settings(void) {
    @autoreleasepool {
        if (@available(macOS 13.0, *)) {
            [SMAppService openSystemSettingsLoginItems];
        }
    }
}
