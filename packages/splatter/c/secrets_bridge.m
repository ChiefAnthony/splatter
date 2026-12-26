#define __STDC_WANT_LIB_EXT1__ 1

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Foundation/Foundation.h>
#import <Security/Security.h>
#include <errno.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <termios.h>
#include <unistd.h>

static NSString *secrets_utf8_nonempty(const uint8_t *ptr, size_t len) {
    if (!ptr || len == 0 || memchr(ptr, 0, len) != NULL) {
        return nil;
    }
    return [[[NSString alloc] initWithBytes:ptr length:len encoding:NSUTF8StringEncoding] autorelease];
}

static void secrets_write_stderr(const uint8_t *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(STDERR_FILENO, buf + off, len - off);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) break;
        off += (size_t)n;
    }
}

int32_t splatter_mac_secret_set(
    const uint8_t *svc, size_t svc_len,
    const uint8_t *acct, size_t acct_len,
    const uint8_t *val, size_t val_len
) {
    @autoreleasepool {
        if (!val && val_len > 0) return 0;
        NSString *svcStr = secrets_utf8_nonempty(svc, svc_len);
        NSString *acctStr = secrets_utf8_nonempty(acct, acct_len);
        if (!svcStr || !acctStr) return 0;

        NSData *valData = [NSData dataWithBytes:(val ? (const void *)val : (const void *)"") length:val_len];
        if (!valData) return 0;

        NSDictionary *addQuery = @{
            (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
            (__bridge id)kSecAttrService: svcStr,
            (__bridge id)kSecAttrAccount: acctStr,
            (__bridge id)kSecValueData: valData,
        };
        OSStatus st = SecItemAdd((__bridge CFDictionaryRef)addQuery, NULL);
        if (st == errSecDuplicateItem) {
            NSDictionary *matchQuery = @{
                (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
                (__bridge id)kSecAttrService: svcStr,
                (__bridge id)kSecAttrAccount: acctStr,
            };
            NSDictionary *updateAttrs = @{
                (__bridge id)kSecValueData: valData,
            };
            st = SecItemUpdate((__bridge CFDictionaryRef)matchQuery, (__bridge CFDictionaryRef)updateAttrs);
        }
        return st == errSecSuccess ? 1 : 0;
    }
}

int64_t splatter_mac_secret_get(
    const uint8_t *svc, size_t svc_len,
    const uint8_t *acct, size_t acct_len,
    uint8_t *out_buf, size_t out_cap
) {
    @autoreleasepool {
        if (!out_buf && out_cap > 0) return -2;
        NSString *svcStr = secrets_utf8_nonempty(svc, svc_len);
        NSString *acctStr = secrets_utf8_nonempty(acct, acct_len);
        if (!svcStr || !acctStr) return -2;

        NSDictionary *query = @{
            (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
            (__bridge id)kSecAttrService: svcStr,
            (__bridge id)kSecAttrAccount: acctStr,
            (__bridge id)kSecReturnData: @YES,
            (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne,
        };
        CFTypeRef result = NULL;
        OSStatus st = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
        if (st == errSecItemNotFound) {
            if (result) CFRelease(result);
            return -1;
        }
        if (st != errSecSuccess || !result) {
            if (result) CFRelease(result);
            return -2;
        }
        if (CFGetTypeID(result) != CFDataGetTypeID()) {
            CFRelease(result);
            return -2;
        }
        CFDataRef data = (CFDataRef)result;
        CFIndex len = CFDataGetLength(data);
        if (len < 0) {
            CFRelease(result);
            return -2;
        }
        if ((size_t)len > out_cap) {
            CFRelease(result);
            return -4;
        }
        if (len > 0) {
            memcpy(out_buf, CFDataGetBytePtr(data), (size_t)len);
        }
        CFRelease(result);
        return (int64_t)len;
    }
}

int32_t splatter_mac_secret_delete(
    const uint8_t *svc, size_t svc_len,
    const uint8_t *acct, size_t acct_len
) {
    @autoreleasepool {
        NSString *svcStr = secrets_utf8_nonempty(svc, svc_len);
        NSString *acctStr = secrets_utf8_nonempty(acct, acct_len);
        if (!svcStr || !acctStr) return 0;

        NSDictionary *query = @{
            (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
            (__bridge id)kSecAttrService: svcStr,
            (__bridge id)kSecAttrAccount: acctStr,
        };
        OSStatus st = SecItemDelete((__bridge CFDictionaryRef)query);
        return (st == errSecSuccess || st == errSecItemNotFound) ? 1 : 0;
    }
}

int64_t splatter_mac_secret_list(
    const uint8_t *svc, size_t svc_len,
    uint8_t *out_buf, size_t out_cap
) {
    @autoreleasepool {
        if (!out_buf && out_cap > 0) return -2;
        NSString *svcStr = secrets_utf8_nonempty(svc, svc_len);
        if (!svcStr) return -2;

        // Only query attributes (never kSecReturnData) so secret values are never read.
        NSDictionary *query = @{
            (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
            (__bridge id)kSecAttrService: svcStr,
            (__bridge id)kSecReturnAttributes: @YES,
            (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitAll,
        };
        CFTypeRef result = NULL;
        OSStatus st = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
        if (st == errSecItemNotFound) {
            if (result) CFRelease(result);
            return 0;
        }
        if (st != errSecSuccess || !result) {
            if (result) CFRelease(result);
            return -2;
        }

        NSMutableString *joined = [NSMutableString string];
        id obj = (__bridge id)result;
        if ([obj isKindOfClass:[NSArray class]]) {
            for (id item in (NSArray *)obj) {
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                id acct = ((NSDictionary *)item)[(__bridge id)kSecAttrAccount];
                if ([acct isKindOfClass:[NSString class]] && ((NSString *)acct).length > 0) {
                    if (joined.length > 0) [joined appendString:@"\n"];
                    [joined appendString:(NSString *)acct];
                }
            }
        } else if ([obj isKindOfClass:[NSDictionary class]]) {
            id acct = ((NSDictionary *)obj)[(__bridge id)kSecAttrAccount];
            if ([acct isKindOfClass:[NSString class]] && ((NSString *)acct).length > 0) {
                [joined appendString:(NSString *)acct];
            }
        }
        CFRelease(result);

        if (joined.length == 0) return 0;
        NSData *data = [joined dataUsingEncoding:NSUTF8StringEncoding];
        if (!data) return -2;
        if (data.length > (NSUInteger)out_cap) return -4;
        memcpy(out_buf, data.bytes, data.length);
        return (int64_t)data.length;
    }
}

int64_t splatter_mac_read_secret_stdin(
    const uint8_t *prompt, size_t prompt_len,
    uint8_t *out_buf, size_t out_cap
) {
    if (!out_buf || out_cap == 0) return -1;

    if (isatty(STDIN_FILENO)) {
        if (prompt && prompt_len > 0) {
            secrets_write_stderr(prompt, prompt_len);
        }
        struct termios orig;
        int have_tty = (tcgetattr(STDIN_FILENO, &orig) == 0);
        if (have_tty) {
            struct termios noecho = orig;
            noecho.c_lflag &= ~(tcflag_t)ECHO;
            (void)tcsetattr(STDIN_FILENO, TCSANOW, &noecho);
        }

        uint8_t ch = 0;
        size_t len = 0;
        int overflow = 0;
        int failed = 0;
        for (;;) {
            ssize_t n = read(STDIN_FILENO, &ch, 1);
            if (n < 0 && errno == EINTR) continue;
            if (n < 0) {
                failed = 1;
                break;
            }
            if (n == 0 || ch == '\n') break;
            if (len < out_cap) {
                out_buf[len++] = ch;
            } else {
                overflow = 1;
            }
        }

        if (have_tty) {
            (void)tcsetattr(STDIN_FILENO, TCSANOW, &orig);
        }
        const uint8_t nl = '\n';
        secrets_write_stderr(&nl, 1);
        (void)memset_s(&ch, sizeof(ch), 0, sizeof(ch));

        if (failed) {
            (void)memset_s(out_buf, out_cap, 0, len);
            return -1;
        }
        if (overflow) {
            (void)memset_s(out_buf, out_cap, 0, len);
            return -4;
        }
        if (len > 0 && out_buf[len - 1] == '\r') {
            out_buf[--len] = 0;
        }
        return (int64_t)len;
    }

    uint8_t tmp[512];
    uint8_t extra[2] = {0, 0};
    size_t extra_len = 0;
    size_t len = 0;
    int overflow = 0;
    int failed = 0;

    for (;;) {
        ssize_t n = read(STDIN_FILENO, tmp, sizeof(tmp));
        if (n < 0 && errno == EINTR) continue;
        if (n < 0) {
            failed = 1;
            break;
        }
        if (n == 0) break;
        for (ssize_t i = 0; i < n; i++) {
            if (len < out_cap) {
                out_buf[len++] = tmp[i];
            } else if (extra_len < sizeof(extra)) {
                extra[extra_len++] = tmp[i];
            } else {
                overflow = 1;
            }
        }
    }
    (void)memset_s(tmp, sizeof(tmp), 0, sizeof(tmp));

    if (failed) {
        (void)memset_s(extra, sizeof(extra), 0, sizeof(extra));
        (void)memset_s(out_buf, out_cap, 0, len);
        return -1;
    }

    // Strip a single trailing \r?\n, accounting for up to 2 trailing bytes past out_cap.
    if (!overflow) {
        if (extra_len == 2) {
            if (extra[0] == '\r' && extra[1] == '\n') {
                extra_len = 0;
            } else {
                overflow = 1;
            }
        } else if (extra_len == 1) {
            if (extra[0] == '\n') {
                extra_len = 0;
                if (len > 0 && out_buf[len - 1] == '\r') {
                    out_buf[--len] = 0;
                }
            } else {
                overflow = 1;
            }
        } else {
            if (len > 0 && out_buf[len - 1] == '\n') {
                out_buf[--len] = 0;
                if (len > 0 && out_buf[len - 1] == '\r') {
                    out_buf[--len] = 0;
                }
            }
        }
    }
    (void)memset_s(extra, sizeof(extra), 0, sizeof(extra));

    if (overflow) {
        (void)memset_s(out_buf, out_cap, 0, len);
        return -4;
    }
    return (int64_t)len;
}

int32_t splatter_mac_paste_text(int32_t target_pid, const uint8_t *text, size_t text_len) {
    @autoreleasepool {
        if (target_pid <= 0 || target_pid == (int32_t)getpid()) return 0;
        if (!text && text_len > 0) return 0;

        NSRunningApplication *app =
            [NSRunningApplication runningApplicationWithProcessIdentifier:(pid_t)target_pid];
        if (!app || app.terminated) return 0;

        NSString *str = [[[NSString alloc] initWithBytes:(text ? (const void *)text : (const void *)"")
                                                  length:text_len
                                                encoding:NSUTF8StringEncoding] autorelease];
        if (!str) return 0;

        NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
        if (!pasteboard) return 0;
        [pasteboard clearContents];
        if (![pasteboard setString:str forType:NSPasteboardTypeString]) return 0;

        if (!AXIsProcessTrusted()) {
            return -2;
        }

        [app activateWithOptions:0];
        usleep(35 * 1000);

        CGEventSourceRef src = CGEventSourceCreate(kCGEventSourceStateCombinedSessionState);
        // kVK_ANSI_V = 9
        CGEventRef down = CGEventCreateKeyboardEvent(src, (CGKeyCode)9, true);
        CGEventRef up = CGEventCreateKeyboardEvent(src, (CGKeyCode)9, false);
        int32_t ok = 0;
        if (down && up) {
            CGEventSetFlags(down, kCGEventFlagMaskCommand);
            CGEventSetFlags(up, kCGEventFlagMaskCommand);
            CGEventPost(kCGHIDEventTap, down);
            CGEventPost(kCGHIDEventTap, up);
            ok = 1;
        }
        if (down) CFRelease(down);
        if (up) CFRelease(up);
        if (src) CFRelease(src);
        return ok;
    }
}
