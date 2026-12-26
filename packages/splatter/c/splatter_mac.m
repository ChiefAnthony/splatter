#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <CoreFoundation/CoreFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <QuartzCore/QuartzCore.h>
#include <stdint.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <errno.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <math.h>

static int g_reopen_fds[2] = {-1, -1};

@interface SplatterReopenHandler : NSObject
- (void)handleReopen:(NSAppleEventDescriptor *)event withReplyEvent:(NSAppleEventDescriptor *)replyEvent;
@end

@implementation SplatterReopenHandler
- (void)handleReopen:(NSAppleEventDescriptor *)event withReplyEvent:(NSAppleEventDescriptor *)replyEvent {
    (void)event;
    (void)replyEvent;
    if (g_reopen_fds[1] >= 0) {
        char byte = 'R';
        ssize_t written = write(g_reopen_fds[1], &byte, 1);
        (void)written;
    }
}
@end

static bool splatter_plist_bool(CFDictionaryRef dict, CFStringRef key) {
    CFTypeRef value = CFDictionaryGetValue(dict, key);
    if (!value) {
        return false;
    }
    CFTypeID tid = CFGetTypeID(value);
    if (tid == CFBooleanGetTypeID()) {
        return CFBooleanGetValue((CFBooleanRef)value);
    }
    if (tid == CFNumberGetTypeID()) {
        int n = 0;
        return CFNumberGetValue((CFNumberRef)value, kCFNumberIntType, &n) && n != 0;
    }
    if (tid == CFStringGetTypeID()) {
        NSString *s = (__bridge NSString *)value;
        return [s isEqualToString:@"1"] || [[s lowercaseString] isEqualToString:@"true"] || [[s lowercaseString] isEqualToString:@"yes"];
    }
    return false;
}

static CFStringRef splatter_copy_string(CFDictionaryRef dict, CFStringRef key) {
    CFTypeRef value = CFDictionaryGetValue(dict, key);
    if (value && CFGetTypeID(value) == CFStringGetTypeID() && CFStringGetLength((CFStringRef)value) > 0) {
        return (CFStringRef)CFRetain(value);
    }
    return NULL;
}

static CFStringRef splatter_bundle_stem(const uint8_t *path, size_t len) {
    while (len > 0 && path[len - 1] == '/') {
        len -= 1;
    }
    size_t end = len;
    while (len > 0 && path[len - 1] != '/') {
        len -= 1;
    }
    size_t start = len;
    size_t stem_len = end - start;
    if (stem_len >= 4) {
        const uint8_t *suffix = path + end - 4;
        if (suffix[0] == '.' &&
            (suffix[1] == 'a' || suffix[1] == 'A') &&
            (suffix[2] == 'p' || suffix[2] == 'P') &&
            (suffix[3] == 'p' || suffix[3] == 'P')) {
            stem_len -= 4;
        }
    }
    return CFStringCreateWithBytes(kCFAllocatorDefault, path + start, (CFIndex)stem_len, kCFStringEncodingUTF8, false);
}

int32_t splatter_mac_frontmost_pid(void) {
    @autoreleasepool {
        NSRunningApplication *app = [[NSWorkspace sharedWorkspace] frontmostApplication];
        // Splatter itself is frontmost while Settings is open, and is never the app to return to.
        if (!app || [app processIdentifier] == getpid()) {
            return -1;
        }
        return (int32_t)[app processIdentifier];
    }
}

int64_t splatter_mac_running_apps(uint8_t *out_buf, size_t out_cap) {
    @autoreleasepool {
        if (!out_buf || out_cap == 0) {
            return -1;
        }
        NSMutableString *joined = [NSMutableString string];
        for (NSRunningApplication *app in [[NSWorkspace sharedWorkspace] runningApplications]) {
            if (app.terminated || app.activationPolicy != NSApplicationActivationPolicyRegular) {
                continue;
            }
            NSURL *url = app.bundleURL;
            NSString *path = url ? url.path : nil;
            if (!path || path.length == 0) {
                continue;
            }
            if (joined.length > 0) {
                [joined appendString:@"\n"];
            }
            [joined appendString:path];
        }
        if (joined.length == 0) {
            return 0;
        }
        NSData *data = [joined dataUsingEncoding:NSUTF8StringEncoding];
        if (!data) {
            return -1;
        }
        if (data.length > (NSUInteger)out_cap) {
            return -4;
        }
        memcpy(out_buf, data.bytes, data.length);
        return (int64_t)data.length;
    }
}

int64_t splatter_mac_read_app_bundle(const uint8_t *path_ptr, size_t path_len, uint8_t *out_buf, size_t out_cap) {
    @autoreleasepool {
        if (!path_ptr || path_len == 0 || !out_buf || out_cap == 0) {
            return -1;
        }
        if (memchr(path_ptr, 0, path_len) != NULL) {
            return -1;
        }
        CFURLRef bundle_url = CFURLCreateFromFileSystemRepresentation(
            kCFAllocatorDefault, path_ptr, (CFIndex)path_len, true);
        if (!bundle_url) {
            return -1;
        }
        CFURLRef plist_url = CFURLCreateCopyAppendingPathComponent(
            kCFAllocatorDefault, bundle_url, CFSTR("Contents/Info.plist"), false);
        if (!plist_url) {
            CFRelease(bundle_url);
            return -1;
        }
        NSData *data = [NSData dataWithContentsOfURL:(__bridge NSURL *)plist_url];
        CFRelease(plist_url);
        if (!data || data.length == 0) {
            CFRelease(bundle_url);
            return -2;
        }
        CFPropertyListRef plist = CFPropertyListCreateWithData(
            kCFAllocatorDefault, (__bridge CFDataRef)data, kCFPropertyListImmutable, NULL, NULL);
        CFRelease(bundle_url);
        if (!plist) {
            return -3;
        }
        if (CFGetTypeID(plist) != CFDictionaryGetTypeID()) {
            CFRelease(plist);
            return -3;
        }
        CFDictionaryRef dict = (CFDictionaryRef)plist;
        CFStringRef display = splatter_copy_string(dict, CFSTR("CFBundleDisplayName"));
        if (!display) {
            display = splatter_copy_string(dict, CFSTR("CFBundleName"));
        }
        if (!display) {
            display = splatter_bundle_stem(path_ptr, path_len);
        }
        CFStringRef bundle_id = splatter_copy_string(dict, CFSTR("CFBundleIdentifier"));
        bool is_bg = splatter_plist_bool(dict, CFSTR("LSBackgroundOnly")) ||
                     splatter_plist_bool(dict, CFSTR("LSUIElement"));
        CFRelease(plist);
        if (!display) {
            if (bundle_id) {
                CFRelease(bundle_id);
            }
            return -3;
        }
        CFStringRef line = CFStringCreateWithFormat(
            kCFAllocatorDefault, NULL, CFSTR("%@\t%@\t%d"), display, bundle_id ? bundle_id : CFSTR(""), is_bg ? 1 : 0);
        CFRelease(display);
        if (bundle_id) {
            CFRelease(bundle_id);
        }
        if (!line) {
            return -5;
        }
        CFIndex string_len = CFStringGetLength(line);
        CFIndex used = 0;
        CFStringGetBytes(line, CFRangeMake(0, string_len), kCFStringEncodingUTF8, 0, false, NULL, 0, &used);
        if (used <= 0) {
            CFRelease(line);
            return -3;
        }
        if ((size_t)used > out_cap) {
            CFRelease(line);
            return -4;
        }
        CFIndex converted = 0;
        CFStringGetBytes(line, CFRangeMake(0, string_len), kCFStringEncodingUTF8, 0, false,
                         out_buf, used, &converted);
        CFRelease(line);
        if (converted != used) {
            return -5;
        }
        return (int64_t)converted;
    }
}

int32_t splatter_mac_launch_app(const uint8_t *path_ptr, size_t path_len) {
    @autoreleasepool {
        if (!path_ptr || path_len == 0 || memchr(path_ptr, 0, path_len) != NULL) {
            return -1;
        }
        CFURLRef url = CFURLCreateFromFileSystemRepresentation(
            kCFAllocatorDefault, path_ptr, (CFIndex)path_len, true);
        if (!url) {
            return -1;
        }
        CFStringRef fs_path = CFURLCopyFileSystemPath(url, kCFURLPOSIXPathStyle);
        BOOL exists = fs_path && [[NSFileManager defaultManager] fileExistsAtPath:(__bridge NSString *)fs_path];
        if (fs_path) {
            CFRelease(fs_path);
        }
        if (!exists) {
            CFRelease(url);
            return -2;
        }
        NSWorkspaceOpenConfiguration *configuration = [NSWorkspaceOpenConfiguration configuration];
        if (!configuration) {
            CFRelease(url);
            return -3;
        }
        [[NSWorkspace sharedWorkspace] openApplicationAtURL:(__bridge NSURL *)url
                                             configuration:configuration
                                           completionHandler:^(NSRunningApplication *app, NSError *error) {
            (void)app;
            (void)error;
        }];
        CFRelease(url);
        return 0;
    }
}

int32_t splatter_mac_open_url_chrome(const uint8_t *url_ptr, size_t url_len) {
    @autoreleasepool {
        if (!url_ptr || url_len == 0 || memchr(url_ptr, 0, url_len) != NULL) {
            return -1;
        }
        NSString *url_str = [[NSString alloc] initWithBytes:url_ptr length:url_len encoding:NSUTF8StringEncoding];
        if (!url_str || url_str.length == 0) {
            return -1;
        }
        NSURL *target_url = [NSURL URLWithString:url_str];
        if (!target_url) {
            return -2;
        }
        NSString *chrome_path = @"/Applications/Google Chrome.app";
        if (![[NSFileManager defaultManager] fileExistsAtPath:chrome_path]) {
            return -3;
        }
        NSURL *chrome_url = [NSURL fileURLWithPath:chrome_path isDirectory:YES];
        NSWorkspaceOpenConfiguration *cfg = [NSWorkspaceOpenConfiguration configuration];
        if (!cfg) {
            return -4;
        }
        [[NSWorkspace sharedWorkspace] openURLs:@[target_url]
                           withApplicationAtURL:chrome_url
                                  configuration:cfg
                              completionHandler:^(NSRunningApplication *app, NSError *error) {
            (void)app;
            (void)error;
        }];
        return 0;
    }
}

int32_t splatter_mac_copy_text(const uint8_t *ptr, size_t len) {
    @autoreleasepool {
        if (!ptr) {
            return -1;
        }
        CFStringRef text = CFStringCreateWithBytes(
            kCFAllocatorDefault, ptr, (CFIndex)len, kCFStringEncodingUTF8, false);
        if (!text) {
            return -1;
        }
        NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
        if (!pasteboard) {
            CFRelease(text);
            return -2;
        }
        [pasteboard clearContents];
        BOOL ok = [pasteboard setString:(__bridge NSString *)text forType:NSPasteboardTypeString];
        CFRelease(text);
        return ok ? 0 : -3;
    }
}

int64_t splatter_mac_read_clipboard(uint8_t *out_buf, size_t out_cap) {
    @autoreleasepool {
        if (!out_buf || out_cap == 0) {
            return -1;
        }
        NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
        if (!pasteboard) {
            return -2;
        }
        NSString *text = [pasteboard stringForType:NSPasteboardTypeString];
        if (!text) {
            return -3;
        }
        NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
        if (!data) {
            return -1;
        }
        NSUInteger n = data.length;
        if (n == 0) {
            return -3;
        }
        if (n > (NSUInteger)out_cap) {
            return -4;
        }
        memcpy(out_buf, data.bytes, n);
        return (int64_t)n;
    }
}

static int64_t splatter_resource_dir(NSString *name, uint8_t *out_buf, size_t out_cap) {
    @autoreleasepool {
        if (!out_buf || out_cap == 0) {
            return -1;
        }
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *dir = nil;
        NSString *res = [[NSBundle mainBundle] resourcePath];
        if (res && res.length > 0) {
            NSString *cand = [res stringByAppendingPathComponent:name];
            BOOL is_dir = NO;
            if ([fm fileExistsAtPath:cand isDirectory:&is_dir] && is_dir) {
                dir = cand;
            }
        }
        // When launched via a symlink outside .app/Contents/MacOS, mainBundle resolves the symlink dir.
        if (!dir) {
            char raw[PATH_MAX];
            char resolved[PATH_MAX];
            uint32_t cap = sizeof(raw);
            if (_NSGetExecutablePath(raw, &cap) == 0 && realpath(raw, resolved) != NULL) {
                NSString *exe = [NSString stringWithUTF8String:resolved];
                NSString *contents = [[exe stringByDeletingLastPathComponent] stringByDeletingLastPathComponent];
                NSString *cand = [[contents stringByAppendingPathComponent:@"Resources"] stringByAppendingPathComponent:name];
                BOOL is_dir = NO;
                if ([fm fileExistsAtPath:cand isDirectory:&is_dir] && is_dir) {
                    dir = cand;
                }
            }
        }
        if (!dir) {
            return -3;
        }
        NSData *data = [dir dataUsingEncoding:NSUTF8StringEncoding];
        if (!data || data.length == 0) {
            return -1;
        }
        if (data.length > (NSUInteger)out_cap) {
            return -4;
        }
        memcpy(out_buf, data.bytes, data.length);
        return (int64_t)data.length;
    }
}

int64_t splatter_mac_bundle_plugins_dir(uint8_t *out_buf, size_t out_cap) {
    return splatter_resource_dir(@"plugins", out_buf, out_cap);
}

int64_t splatter_mac_bundle_assets_dir(uint8_t *out_buf, size_t out_cap) {
    return splatter_resource_dir(@"assets", out_buf, out_cap);
}

int32_t splatter_mac_open_file(const uint8_t *path_ptr, size_t path_len) {
    @autoreleasepool {
        if (!path_ptr || path_len == 0 || memchr(path_ptr, 0, path_len) != NULL) {
            return -1;
        }
        NSString *path = [[NSString alloc] initWithBytes:path_ptr length:path_len encoding:NSUTF8StringEncoding];
        if (!path || ![[NSFileManager defaultManager] fileExistsAtPath:path]) {
            return -2;
        }
        NSWorkspace *workspace = [NSWorkspace sharedWorkspace];
        NSURL *url = [NSURL fileURLWithPath:path];
        if ([workspace URLForApplicationToOpenURL:url] && [workspace openURL:url]) {
            return 0;
        }
        // No app claims .toml on a stock Mac, so fall back to TextEdit.
        NSURL *editor = [workspace URLForApplicationWithBundleIdentifier:@"com.apple.TextEdit"];
        if (!editor) {
            return -3;
        }
        [workspace openURLs:@[url] withApplicationAtURL:editor configuration:[NSWorkspaceOpenConfiguration configuration] completionHandler:nil];
        return 0;
    }
}

int32_t splatter_mac_focus_settings(void) {
    @autoreleasepool {
        if (!NSApp) {
            return -1;
        }
        for (NSWindow *win in [NSApp windows]) {
            if ([win isKindOfClass:[NSPanel class]] || ![win isVisible] || !(win.styleMask & NSWindowStyleMaskTitled)) {
                continue;
            }
            win.styleMask &= ~(NSWindowStyleMaskResizable | NSWindowStyleMaskMiniaturizable);
            win.collectionBehavior = NSWindowCollectionBehaviorMoveToActiveSpace | NSWindowCollectionBehaviorFullScreenAuxiliary;
            [NSApp activateIgnoringOtherApps:YES];
            [win makeKeyAndOrderFront:nil];
            return 0;
        }
        return -2;
    }
}

int32_t splatter_mac_centered_origin(double w, double h, double *out_xy, size_t out_cap) {
    if (!out_xy || out_cap < 2 || !isfinite(w) || !isfinite(h) || w <= 0.0 || h <= 0.0) {
        return -1;
    }
    if (!NSApp) {
        CGDirectDisplayID main_id = CGMainDisplayID();
        CGRect main_b = CGDisplayBounds(main_id);
        if (main_b.size.width <= 0.0 || main_b.size.height <= 0.0) {
            return -2;
        }
        CGDirectDisplayID target_id = main_id;
        CGEventRef ev = CGEventCreate(NULL);
        if (ev) {
            CGPoint pt = CGEventGetLocation(ev);
            CFRelease(ev);
            CGDirectDisplayID hit = 0;
            uint32_t count = 0;
            if (CGGetDisplaysWithPoint(pt, 1, &hit, &count) == kCGErrorSuccess && count > 0) {
                target_id = hit;
            }
        }
        CGRect tb = CGDisplayBounds(target_id);
        if (tb.size.width <= 0.0 || tb.size.height <= 0.0) {
            return -3;
        }
        double appkit_y = main_b.size.height - (tb.origin.y + tb.size.height);
        double vis_h = tb.size.height > 30.0 ? (tb.size.height - 30.0) : tb.size.height;
        out_xy[0] = round(tb.origin.x + (tb.size.width - w) * 0.5);
        out_xy[1] = round(appkit_y + (vis_h - h) * 0.68);
        return 0;
    }
    @autoreleasepool {
        NSArray<NSScreen *> *screens = [NSScreen screens];
        if (!screens || screens.count == 0) {
            return -2;
        }
        NSPoint mouse = [NSEvent mouseLocation];
        NSScreen *target = nil;
        for (NSScreen *scr in screens) {
            if (NSMouseInRect(mouse, scr.frame, NO)) {
                target = scr;
                break;
            }
        }
        if (!target) {
            target = [NSScreen mainScreen];
        }
        if (!target) {
            target = screens.firstObject;
        }
        if (!target) {
            return -2;
        }
        NSRect vf = [target visibleFrame];
        if (vf.size.width <= 0.0 || vf.size.height <= 0.0) {
            return -3;
        }
        out_xy[0] = round(vf.origin.x + (vf.size.width - w) * 0.5);
        out_xy[1] = round(vf.origin.y + (vf.size.height - h) * 0.68);
        return 0;
    }
}

static void splatter_trim_panel_backing(NSWindow *win) {
    if (!win || !win.contentView) return;
    for (NSView *sub in win.contentView.subviews) {
        if ([sub isKindOfClass:[NSVisualEffectView class]]) continue;
        id layer = (id)sub.layer;
        if (layer && [NSStringFromClass([layer class]) containsString:@"Metal"]) continue;
        sub.hidden = YES;
    }
}

int32_t splatter_mac_clip_panel_corners(double radius) {
    @autoreleasepool {
        if (!NSApp) return -1;
        for (NSWindow *win in [NSApp windows]) {
            if (![win isKindOfClass:[NSPanel class]] || !win.contentView) continue;
            NSView *root = win.contentView;
            CGFloat r = (isfinite(radius) && radius > 0.0) ? (CGFloat)radius : 0.0;
            root.wantsLayer = YES;
            root.layer.cornerRadius = r;
            root.layer.cornerCurve = kCACornerCurveContinuous;
            root.layer.masksToBounds = r > 0.0;
            splatter_trim_panel_backing(win);
            [win invalidateShadow];
        }
        return 0;
    }
}

int32_t splatter_mac_harden_floating_panel(void) {
    @autoreleasepool {
        if (!NSApp) {
            return -1;
        }
        if ([NSApp activationPolicy] != NSApplicationActivationPolicyAccessory) {
            [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        }
        NSWindowCollectionBehavior behavior =
            NSWindowCollectionBehaviorCanJoinAllSpaces |
            NSWindowCollectionBehaviorFullScreenAuxiliary |
            NSWindowCollectionBehaviorStationary |
            NSWindowCollectionBehaviorIgnoresCycle;
        for (NSWindow *win in [NSApp windows]) {
            if ([win isKindOfClass:[NSPanel class]]) {
                NSPanel *panel = (NSPanel *)win;
                panel.floatingPanel = YES;
                panel.becomesKeyOnlyIfNeeded = NO;
                panel.hidesOnDeactivate = NO;
                panel.movable = NO;
                panel.movableByWindowBackground = NO;
                panel.level = NSPopUpMenuWindowLevel;
                panel.collectionBehavior = behavior;
                [panel setAccessibilitySubrole:NSAccessibilitySystemFloatingWindowSubrole];
                splatter_trim_panel_backing(panel);
            }
        }
        return 0;
    }
}

int32_t splatter_mac_panel_is_key(void) {
    @autoreleasepool {
        if (!NSApp || ![NSApp isActive]) {
            return 0;
        }
        for (NSWindow *win in [NSApp windows]) {
            if ([win isKindOfClass:[NSPanel class]] && [win isVisible] && [win isKeyWindow]) {
                return 1;
            }
        }
        return 0;
    }
}

int32_t splatter_mac_activate_self(void) {
    @autoreleasepool {
        if (!NSApp) {
            return -1;
        }
        splatter_mac_harden_floating_panel();
        int32_t activated_visible = 0;
        for (NSWindow *win in [NSApp windows]) {
            if ([win isKindOfClass:[NSPanel class]] && [win isVisible]) {
                if (!activated_visible) {
                    [NSApp activateIgnoringOtherApps:YES];
                }
                [win orderFrontRegardless];
                [win makeKeyWindow];
                activated_visible = 1;
            }
        }
        return activated_visible ? 0 : -2;
    }
}

int32_t splatter_mac_restore_app(int32_t pid) {
    @autoreleasepool {
        if (pid <= 0 || pid == (int32_t)getpid()) {
            return -1;
        }
        NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:(pid_t)pid];
        if (!app || app.terminated) {
            return -2;
        }
        [app activateWithOptions:0];
        return 0;
    }
}

int32_t splatter_mac_install_reopen_pipe(void) {
    @autoreleasepool {
        if (g_reopen_fds[0] >= 0) {
            return g_reopen_fds[0];
        }
        int fds[2] = {-1, -1};
        if (pipe(fds) != 0) {
            return -1;
        }
        for (int i = 0; i < 2; i++) {
            int fl = fcntl(fds[i], F_GETFL);
            if (fl < 0 || fcntl(fds[i], F_SETFL, fl | O_NONBLOCK) != 0) {
                close(fds[0]);
                close(fds[1]);
                return -1;
            }
            int fdfl = fcntl(fds[i], F_GETFD);
            if (fdfl < 0 || fcntl(fds[i], F_SETFD, fdfl | FD_CLOEXEC) != 0) {
                close(fds[0]);
                close(fds[1]);
                return -1;
            }
        }
        g_reopen_fds[0] = fds[0];
        g_reopen_fds[1] = fds[1];
        static SplatterReopenHandler *handler = nil;
        if (!handler) {
            handler = [[SplatterReopenHandler alloc] init];
        }
        [[NSAppleEventManager sharedAppleEventManager]
            setEventHandler:handler
                andSelector:@selector(handleReopen:withReplyEvent:)
              forEventClass:(AEEventClass)0x61657674
                 andEventID:(AEEventID)0x72617070];
        return g_reopen_fds[0];
    }
}

int32_t splatter_mac_drain_reopen_pipe(int32_t fd) {
    if (fd < 0) {
        return 0;
    }
    char buf[64];
    int32_t drained = 0;
    for (;;) {
        ssize_t n = read(fd, buf, sizeof(buf));
        if (n > 0) {
            drained = 1;
            continue;
        }
        if (n < 0 && errno == EINTR) {
            continue;
        }
        break;
    }
    return drained;
}

int64_t splatter_mac_clipboard_change_count(void) {
    @autoreleasepool {
        NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
        if (!pasteboard) {
            return -1;
        }
        return (int64_t)[pasteboard changeCount];
    }
}

int32_t splatter_mac_clipboard_is_concealed(void) {
    @autoreleasepool {
        NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
        if (!pasteboard) {
            return 0;
        }
        NSArray<NSPasteboardType> *types = [pasteboard types];
        if (!types) {
            return 0;
        }
        for (NSPasteboardType t in types) {
            if ([t isEqualToString:@"org.nspasteboard.ConcealedType"] ||
                [t isEqualToString:@"org.nspasteboard.TransientType"] ||
                [t isEqualToString:@"org.nspasteboard.AutoGeneratedType"] ||
                [t isEqualToString:@"com.agilebits.onepassword"]) {
                return 1;
            }
        }
        return 0;
    }
}

int64_t splatter_mac_frontmost_app_name(uint8_t *out_buf, size_t out_cap) {
    @autoreleasepool {
        if (!out_buf || out_cap == 0) {
            return -1;
        }
        NSRunningApplication *app = [[NSWorkspace sharedWorkspace] frontmostApplication];
        if (!app) {
            return -1;
        }
        NSString *name = [app localizedName];
        if (!name) {
            return -1;
        }
        if (name.length == 0) {
            return 0;
        }
        NSData *data = [name dataUsingEncoding:NSUTF8StringEncoding];
        if (!data || data.length > (NSUInteger)out_cap) {
            return -1;
        }
        if (data.length > 0) {
            memcpy(out_buf, data.bytes, data.length);
        }
        return (int64_t)data.length;
    }
}

int32_t splatter_mac_chmod_0600(const uint8_t *path_ptr, size_t path_len) {
    if (!path_ptr || path_len == 0 || path_len >= PATH_MAX || memchr(path_ptr, 0, path_len) != NULL) {
        return 0;
    }
    char path[PATH_MAX];
    memcpy(path, path_ptr, path_len);
    path[path_len] = '\0';
    return chmod(path, 0600) == 0 ? 1 : 0;
}
