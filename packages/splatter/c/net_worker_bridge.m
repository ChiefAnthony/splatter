#import <Foundation/Foundation.h>
#import <Security/Security.h>
#include <dispatch/dispatch.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern char **environ;

enum {
    NET_MAX_FRAME = 8 * 1024 * 1024,
    NET_HTTP_MAX_BODY = 262144,
    NET_HTTP_MAX_TIMEOUT_MS = 2500,
    NET_HTTP_DEFAULT_TIMEOUT_MS = 2000,
    NET_EXCHANGE_DEADLINE_MS = 15000,
    NET_IDLE_SEC = 30,
    NET_CACHE_MAX_ENTRIES = 128
};

typedef struct {
    uint8_t *bytes;
    size_t len;
    uint64_t gen;
} NetReply;

@interface SplatterNetCacheEntry : NSObject
@property (nonatomic, assign) uint32_t status;
@property (nonatomic, copy) NSString *body;
@property (nonatomic, assign) int64_t expiresAtMs;
@end

@implementation SplatterNetCacheEntry
- (void)dealloc {
    [_body release];
    [super dealloc];
}
@end

static int net_url_allowed(NSURL *url, NSSet<NSString *> *allowedHosts) {
    if (!url || !allowedHosts || allowedHosts.count == 0) return 0;
    NSString *scheme = url.scheme.lowercaseString;
    NSString *host = url.host.lowercaseString;
    if (!scheme || !host || host.length == 0) return 0;
    if ([scheme isEqualToString:@"https"]) {
        return [allowedHosts containsObject:host] ? 1 : 0;
    }
    if ([scheme isEqualToString:@"http"]) {
        if (!([host isEqualToString:@"localhost"] || [host isEqualToString:@"127.0.0.1"])) {
            return 0;
        }
        return [allowedHosts containsObject:host] ? 1 : 0;
    }
    return 0;
}

static int net_effective_port(NSURL *url) {
    if (!url) return -1;
    if (url.port) return [url.port intValue];
    NSString *scheme = url.scheme.lowercaseString;
    if ([scheme isEqualToString:@"https"]) return 443;
    if ([scheme isEqualToString:@"http"]) return 80;
    return -1;
}

@interface SplatterNetDelegate : NSObject <NSURLSessionDataDelegate, NSURLSessionTaskDelegate>
@property (nonatomic, retain) NSSet<NSString *> *allowedHosts;
@property (nonatomic, copy) NSString *originalScheme;
@property (nonatomic, copy) NSString *originalHost;
@property (nonatomic, assign) int originalPort;
@property (nonatomic, assign) BOOL hasSecretHeaders;
@property (nonatomic, assign) BOOL redirectBlocked;
@property (nonatomic, assign) BOOL bodyTooLarge;
@property (nonatomic, assign) uint32_t statusCode;
@property (nonatomic, retain) NSMutableData *receivedData;
@property (nonatomic, copy) NSString *errorMessage;
@property (nonatomic, assign) dispatch_semaphore_t doneSem;
@end

@implementation SplatterNetDelegate
- (instancetype)init {
    self = [super init];
    if (self) {
        _receivedData = [[NSMutableData alloc] init];
    }
    return self;
}

- (void)setDoneSem:(dispatch_semaphore_t)sem {
    if (_doneSem == sem) return;
    if (_doneSem) dispatch_release(_doneSem);
    _doneSem = sem;
    if (_doneSem) dispatch_retain(_doneSem);
}

- (void)dealloc {
    [_allowedHosts release];
    [_originalScheme release];
    [_originalHost release];
    [_receivedData release];
    [_errorMessage release];
    if (_doneSem) dispatch_release(_doneSem);
    [super dealloc];
}

- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
willPerformHTTPRedirection:(NSHTTPURLResponse *)response
        newRequest:(NSURLRequest *)request
 completionHandler:(void (^)(NSURLRequest * _Nullable))completionHandler {
    (void)session;
    (void)task;
    (void)response;
    NSURL *nextURL = request.URL;
    if (!nextURL || !net_url_allowed(nextURL, self.allowedHosts)) {
        self.redirectBlocked = YES;
        completionHandler(nil);
        return;
    }
    // Never forward secret headers across any origin change (scheme, host, or port).
    if (self.hasSecretHeaders) {
        NSString *nextScheme = nextURL.scheme.lowercaseString;
        NSString *nextHost = nextURL.host.lowercaseString;
        int nextPort = net_effective_port(nextURL);
        if (!self.originalScheme || !self.originalHost ||
            ![nextScheme isEqualToString:self.originalScheme] ||
            ![nextHost isEqualToString:self.originalHost] ||
            nextPort != self.originalPort) {
            self.redirectBlocked = YES;
            completionHandler(nil);
            return;
        }
    }
    completionHandler(request);
}

- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)dataTask
didReceiveResponse:(NSURLResponse *)response
 completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    (void)session;
    (void)dataTask;
    if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
        self.statusCode = (uint32_t)((NSHTTPURLResponse *)response).statusCode;
    }
    if (response.expectedContentLength > (long long)NET_HTTP_MAX_BODY) {
        self.bodyTooLarge = YES;
        completionHandler(NSURLSessionResponseCancel);
        return;
    }
    completionHandler(NSURLSessionResponseAllow);
}

- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)dataTask
    didReceiveData:(NSData *)data {
    (void)session;
    if (self.receivedData.length + data.length > (NSUInteger)NET_HTTP_MAX_BODY) {
        self.bodyTooLarge = YES;
        [dataTask cancel];
        return;
    }
    [self.receivedData appendData:data];
}

- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
didCompleteWithError:(NSError *)error {
    (void)session;
    (void)task;
    if (error && !self.bodyTooLarge && !self.redirectBlocked) {
        self.errorMessage = error.localizedDescription ?: @"network request failed";
    }
    if (self.doneSem) {
        dispatch_semaphore_signal(self.doneSem);
    }
}
@end

static dispatch_queue_t g_net_queue = NULL;
static dispatch_source_t g_net_idle = NULL;
static int g_net_ready[2] = {-1, -1};
static int g_net_cancel[2] = {-1, -1};
static int g_net_channel = -1;
static pid_t g_net_child = -1;

static pthread_mutex_t g_net_mutex = PTHREAD_MUTEX_INITIALIZER;
static uint64_t g_net_gen = 0;
static NSURLSessionDataTask *g_net_active_task = nil;
static NSMutableDictionary<NSString *, SplatterNetCacheEntry *> *g_net_cache = nil;

// Only the UI thread accesses g_net_received.
static NetReply g_net_received = {0};

static int64_t net_now_ms(void) {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1000000;
}

static void net_drain_cancel_pipe(void) {
    if (g_net_cancel[0] < 0) return;
    uint8_t buf[64];
    for (;;) {
        ssize_t n = read(g_net_cancel[0], buf, sizeof(buf));
        if (n > 0) continue;
        if (n < 0 && errno == EINTR) continue;
        break;
    }
}

static void net_signal_cancel_pipe(void) {
    if (g_net_cancel[1] < 0) return;
    uint8_t b = 'C';
    ssize_t n;
    do { n = write(g_net_cancel[1], &b, 1); } while (n < 0 && errno == EINTR);
    (void)n;
}

static int net_is_cancelled(uint64_t my_gen) {
    pthread_mutex_lock(&g_net_mutex);
    int cancelled = (g_net_gen != my_gen);
    pthread_mutex_unlock(&g_net_mutex);
    return cancelled;
}

static void net_stop_child(void) {
    if (g_net_channel >= 0) close(g_net_channel);
    g_net_channel = -1;
    if (g_net_child > 0) {
        kill(g_net_child, SIGKILL);
        while (waitpid(g_net_child, NULL, 0) < 0 && errno == EINTR) {}
        g_net_child = -1;
    }
}

static int net_helper_path(char resolved[PATH_MAX]) {
    char path[PATH_MAX];
    uint32_t cap = sizeof(path);
    if (_NSGetExecutablePath(path, &cap) || !realpath(path, resolved)) return -1;
    char *name = strrchr(resolved, '/');
    if (!name || (size_t)(name - resolved) + sizeof("/splatter-worker") > PATH_MAX) return -1;
    strcpy(name, "/splatter-worker");
    return access(resolved, X_OK);
}

static int net_start_child(void) {
    char resolved[PATH_MAX];
    if (net_helper_path(resolved)) return -1;
    int pair[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, pair)) return -1;
    int yes = 1;
    int status = -1;
    posix_spawn_file_actions_t io;
    posix_spawnattr_t attr;
    if (setsockopt(pair[0], SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes)) ||
        fcntl(pair[0], F_SETFL, O_NONBLOCK) || fcntl(pair[0], F_SETFD, FD_CLOEXEC) ||
        posix_spawn_file_actions_init(&io)) goto done;
    if (posix_spawnattr_init(&attr)) goto destroy_io;
    if (!posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT) &&
        !posix_spawn_file_actions_adddup2(&io, pair[1], STDIN_FILENO) &&
        !posix_spawn_file_actions_adddup2(&io, pair[1], STDOUT_FILENO) &&
        !posix_spawn_file_actions_addopen(&io, STDERR_FILENO, "/dev/null", O_WRONLY, 0)) {
        char *argv[] = {resolved, NULL};
        pid_t pid;
        status = posix_spawn(&pid, resolved, &io, &attr, argv, environ);
        if (!status) {
            g_net_channel = pair[0];
            g_net_child = pid;
        }
    }
    posix_spawnattr_destroy(&attr);
destroy_io:
    posix_spawn_file_actions_destroy(&io);
done:
    close(pair[1]);
    if (status) close(pair[0]);
    return status;
}

static int net_available(short events, int64_t end, uint64_t my_gen) {
    for (;;) {
        if (net_is_cancelled(my_gen)) return 0;
        int64_t left = end - net_now_ms();
        if (left <= 0) return 0;
        struct pollfd fds[2];
        fds[0].fd = g_net_channel;
        fds[0].events = events;
        fds[0].revents = 0;
        fds[1].fd = g_net_cancel[0];
        fds[1].events = POLLIN;
        fds[1].revents = 0;
        int n = poll(fds, g_net_cancel[0] >= 0 ? 2 : 1, (int)left);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return 0;
        if (g_net_cancel[0] >= 0 && (fds[1].revents & POLLIN)) {
            net_drain_cancel_pipe();
            if (net_is_cancelled(my_gen)) return 0;
            continue;
        }
        return (fds[0].revents & (events | POLLHUP | POLLERR)) != 0;
    }
}

static int net_write_all(const uint8_t *buf, size_t len, int64_t end, uint64_t my_gen) {
    while (len > 0) {
        if (!net_available(POLLOUT, end, my_gen)) return -1;
        ssize_t n = write(g_net_channel, buf, len);
        if (n < 0 && (errno == EAGAIN || errno == EINTR)) continue;
        if (n <= 0) return -1;
        buf += (size_t)n;
        len -= (size_t)n;
    }
    return 0;
}

static int net_read_line(int64_t end, uint64_t my_gen, uint8_t **out_bytes, size_t *out_len) {
    size_t cap = 4096;
    size_t len = 0;
    uint8_t *buf = malloc(cap);
    if (!buf) return -1;

    while (net_available(POLLIN, end, my_gen)) {
        ssize_t n = read(g_net_channel, buf + len, cap - len);
        if (n < 0 && (errno == EAGAIN || errno == EINTR)) continue;
        if (n <= 0) goto fail;
        const uint8_t *nl = memchr(buf + len, '\n', (size_t)n);
        len += (size_t)n;
        if (nl) {
            if (nl != buf + len - 1 || len == 1) goto fail;
            *out_bytes = buf;
            *out_len = len;
            return 0;
        }
        if (len == cap) {
            if (cap >= NET_MAX_FRAME) goto fail;
            cap *= 2;
            if (cap > NET_MAX_FRAME) cap = NET_MAX_FRAME;
            uint8_t *grown = realloc(buf, cap);
            if (!grown) goto fail;
            buf = grown;
        }
    }
fail:
    free(buf);
    return -1;
}

static NSString *net_extract_origin(id originVal) {
    if ([originVal isKindOfClass:[NSString class]]) {
        NSString *lower = [(NSString *)originVal lowercaseString];
        if ([lower isEqualToString:@"bundled"]) return @"bundled";
        if ([lower isEqualToString:@"user"]) return @"user";
        return nil;
    }
    if ([originVal isKindOfClass:[NSDictionary class]]) {
        NSDictionary *d = (NSDictionary *)originVal;
        if (d[@"Bundled"] != nil || d[@"bundled"] != nil) return @"bundled";
        if (d[@"User"] != nil || d[@"user"] != nil) return @"user";
        return nil;
    }
    return nil;
}

static NSString *net_keychain_secret(NSString *service, NSString *account) {
    if (!service || service.length == 0 || !account || account.length == 0) return nil;
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: service,
        (__bridge id)kSecAttrAccount: account,
        (__bridge id)kSecReturnData: @YES,
        (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne,
    };
    CFTypeRef result = NULL;
    OSStatus st = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
    if (st != errSecSuccess || !result) {
        if (result) CFRelease(result);
        return nil;
    }
    if (CFGetTypeID(result) != CFDataGetTypeID()) {
        CFRelease(result);
        return nil;
    }
    NSData *data = (__bridge NSData *)result;
    NSString *secret = [[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] autorelease];
    CFRelease(result);
    if (!secret) return nil;
    if ([secret rangeOfString:@"\r"].location != NSNotFound ||
        [secret rangeOfString:@"\n"].location != NSNotFound) {
        return nil;
    }
    return secret;
}

static NSData *net_encode_http_resp(BOOL ok, uint32_t status, NSString *body, NSString *error) {
    NSDictionary *dict = @{
        @"ok": @(ok),
        @"status": @(status),
        @"body": body ? body : @"",
        @"error": error ? error : @"",
    };
    NSData *json = [NSJSONSerialization dataWithJSONObject:dict options:0 error:nil];
    if (!json) {
        const char *fb = "{\"ok\":false,\"status\":0,\"body\":\"\",\"error\":\"json encode failed\"}\n";
        return [NSData dataWithBytes:fb length:strlen(fb)];
    }
    NSMutableData *line = [NSMutableData dataWithCapacity:json.length + 1];
    [line appendData:json];
    const uint8_t nl = '\n';
    [line appendBytes:&nl length:1];
    return line;
}

static int net_copy_resp(NSData *data, uint8_t **out_bytes, size_t *out_len) {
    if (!data || data.length == 0) return -1;
    uint8_t *buf = malloc(data.length);
    if (!buf) return -1;
    memcpy(buf, data.bytes, data.length);
    *out_bytes = buf;
    *out_len = data.length;
    return 0;
}

static int net_url_has_userinfo(NSString *urlStr, NSURL *url) {
    if (!urlStr || !url) return 1;
    if (url.user != nil || url.password != nil) return 1;
    NSRange sep = [urlStr rangeOfString:@"://"];
    if (sep.location == NSNotFound) return 1;
    NSUInteger start = NSMaxRange(sep);
    NSUInteger len = urlStr.length;
    NSCharacterSet *stops = [NSCharacterSet characterSetWithCharactersInString:@"/?#"];
    NSRange stop = [urlStr rangeOfCharacterFromSet:stops options:0 range:NSMakeRange(start, len - start)];
    NSUInteger authEnd = (stop.location == NSNotFound) ? len : stop.location;
    NSRange atRange = [urlStr rangeOfString:@"@" options:0 range:NSMakeRange(start, authEnd - start)];
    return atRange.location != NSNotFound ? 1 : 0;
}

static NSDictionary<NSString *, NSDictionary *> *net_parse_launcher_policy(const uint8_t *request, size_t len) {
    NSMutableDictionary<NSString *, NSDictionary *> *policy = [NSMutableDictionary dictionary];
    if (!request || len == 0) return policy;
    size_t json_len = len;
    while (json_len > 0 && (request[json_len - 1] == '\n' || request[json_len - 1] == '\r')) {
        json_len -= 1;
    }
    NSData *raw = [NSData dataWithBytesNoCopy:(void *)request length:json_len freeWhenDone:NO];
    id outer = [NSJSONSerialization JSONObjectWithData:raw options:0 error:nil];
    if (![outer isKindOfClass:[NSDictionary class]]) return policy;
    id routesObj = ((NSDictionary *)outer)[@"routes"];
    if (![routesObj isKindOfClass:[NSArray class]]) return policy;

    NSMutableSet<NSString *> *seenIds = [NSMutableSet set];
    NSMutableSet<NSString *> *ambiguousIds = [NSMutableSet set];
    for (id rObj in (NSArray *)routesObj) {
        if (![rObj isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *route = (NSDictionary *)rObj;
        id manifestObj = route[@"manifest"];
        if (![manifestObj isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *manifest = (NSDictionary *)manifestObj;
        NSString *pluginId = [manifest[@"id"] isKindOfClass:[NSString class]] ? manifest[@"id"] : nil;
        if (!pluginId || pluginId.length == 0) continue;

        if ([seenIds containsObject:pluginId]) {
            [ambiguousIds addObject:pluginId];
            [policy removeObjectForKey:pluginId];
            continue;
        }
        [seenIds addObject:pluginId];
        if ([ambiguousIds containsObject:pluginId]) continue;

        NSString *originStr = route[@"origin"] ? net_extract_origin(route[@"origin"]) : @"user";
        if (!originStr) originStr = @"user";
        NSString *digest = [route[@"digest"] isKindOfClass:[NSString class]] ? route[@"digest"] : @"";

        NSMutableSet<NSString *> *allowedHosts = [NSMutableSet set];
        NSMutableArray<NSDictionary *> *secretBindings = [NSMutableArray array];
        id capsObj = manifest[@"caps"];
        if ([capsObj isKindOfClass:[NSDictionary class]]) {
            NSDictionary *caps = (NSDictionary *)capsObj;
            if ([caps[@"net_hosts"] isKindOfClass:[NSArray class]]) {
                for (id h in (NSArray *)caps[@"net_hosts"]) {
                    if ([h isKindOfClass:[NSString class]] && ((NSString *)h).length > 0) {
                        [allowedHosts addObject:[(NSString *)h lowercaseString]];
                    }
                }
            }
            if ([caps[@"secrets"] isKindOfClass:[NSArray class]]) {
                for (id sObj in (NSArray *)caps[@"secrets"]) {
                    if (![sObj isKindOfClass:[NSDictionary class]]) continue;
                    NSDictionary *sb = (NSDictionary *)sObj;
                    NSString *key = [sb[@"key"] isKindOfClass:[NSString class]] ? sb[@"key"] : nil;
                    NSString *host = [sb[@"host"] isKindOfClass:[NSString class]] ? [(NSString *)sb[@"host"] lowercaseString] : nil;
                    NSString *header = [sb[@"header"] isKindOfClass:[NSString class]] ? [(NSString *)sb[@"header"] lowercaseString] : nil;
                    if (key.length > 0 && host.length > 0 && header.length > 0) {
                        [secretBindings addObject:@{@"key": key, @"host": host, @"header": header}];
                    }
                }
            }
        }
        if (allowedHosts.count == 0) continue;

        int64_t timeoutMs = NET_HTTP_DEFAULT_TIMEOUT_MS;
        if ([manifest[@"timeout_ms"] isKindOfClass:[NSNumber class]]) {
            timeoutMs = [(NSNumber *)manifest[@"timeout_ms"] longLongValue];
        }
        if (timeoutMs <= 0) timeoutMs = NET_HTTP_DEFAULT_TIMEOUT_MS;
        if (timeoutMs > NET_HTTP_MAX_TIMEOUT_MS) timeoutMs = NET_HTTP_MAX_TIMEOUT_MS;

        int64_t cacheTtlS = 0;
        if ([manifest[@"cache_ttl_s"] isKindOfClass:[NSNumber class]]) {
            cacheTtlS = [(NSNumber *)manifest[@"cache_ttl_s"] longLongValue];
        }
        if (cacheTtlS < 0) cacheTtlS = 0;

        policy[pluginId] = @{
            @"origin": originStr,
            @"digest": digest,
            @"allowed_hosts": allowedHosts,
            @"secrets": secretBindings,
            @"timeout_ms": @(timeoutMs),
            @"cache_ttl_s": @(cacheTtlS),
        };
    }
    return policy;
}

static BOOL net_secret_binding_allowed(NSArray<NSDictionary *> *bindings, NSString *host, NSString *headerName, NSString *secretKey) {
    if (!bindings || !host || !headerName || !secretKey) return NO;
    NSString *lowerHost = [host lowercaseString];
    NSString *lowerHeader = [headerName lowercaseString];
    for (NSDictionary *sb in bindings) {
        if ([sb[@"host"] isEqualToString:lowerHost] &&
            [sb[@"header"] isEqualToString:lowerHeader] &&
            [sb[@"key"] isEqualToString:secretKey]) {
            return YES;
        }
    }
    return NO;
}

static int net_handle_http_req(
    const uint8_t *line,
    size_t line_len,
    uint64_t my_gen,
    NSDictionary<NSString *, NSDictionary *> *policyByPlugin,
    uint8_t **out_bytes,
    size_t *out_len
) {
    @autoreleasepool {
        if (net_is_cancelled(my_gen)) {
            return net_copy_resp(net_encode_http_resp(NO, 0, @"", @"cancelled"), out_bytes, out_len);
        }

        // Strip trailing newline if present before JSON parse.
        size_t json_len = line_len;
        while (json_len > 0 && (line[json_len - 1] == '\n' || line[json_len - 1] == '\r')) {
            json_len -= 1;
        }
        NSData *raw = [NSData dataWithBytesNoCopy:(void *)line length:json_len freeWhenDone:NO];
        NSError *parseErr = nil;
        id outer = [NSJSONSerialization JSONObjectWithData:raw options:0 error:&parseErr];
        if (![outer isKindOfClass:[NSDictionary class]]) {
            return net_copy_resp(net_encode_http_resp(NO, 0, @"", @"invalid http_req json"), out_bytes, out_len);
        }
        id reqObj = ((NSDictionary *)outer)[@"http_req"];
        if (![reqObj isKindOfClass:[NSDictionary class]]) {
            return net_copy_resp(net_encode_http_resp(NO, 0, @"", @"missing http_req object"), out_bytes, out_len);
        }
        NSDictionary *req = (NSDictionary *)reqObj;

        NSString *pluginId = [req[@"plugin_id"] isKindOfClass:[NSString class]] ? req[@"plugin_id"] : nil;
        if (!pluginId || pluginId.length == 0) {
            return net_copy_resp(net_encode_http_resp(NO, 0, @"", @"missing plugin_id"), out_bytes, out_len);
        }

        // Authorize strictly against launcher-supplied granted route policy; never trust worker claims.
        NSDictionary *policy = policyByPlugin ? policyByPlugin[pluginId] : nil;
        if (!policy) {
            return net_copy_resp(net_encode_http_resp(NO, 0, @"", @"plugin not authorized for network request"), out_bytes, out_len);
        }
        NSString *originStr = policy[@"origin"];
        NSString *digest = policy[@"digest"];
        NSSet<NSString *> *allowedHosts = policy[@"allowed_hosts"];
        NSArray<NSDictionary *> *secretBindings = policy[@"secrets"];
        int64_t policyTimeoutMs = [policy[@"timeout_ms"] longLongValue];
        int64_t cacheTtlS = [policy[@"cache_ttl_s"] longLongValue];

        NSString *methodRaw = [req[@"method"] isKindOfClass:[NSString class]] ? req[@"method"] : @"GET";
        NSString *method = [[methodRaw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] uppercaseString];
        if (!([method isEqualToString:@"GET"] || [method isEqualToString:@"POST"] || [method isEqualToString:@"HEAD"])) {
            return net_copy_resp(net_encode_http_resp(NO, 0, @"", @"method not allowed"), out_bytes, out_len);
        }

        NSString *urlStr = [req[@"url"] isKindOfClass:[NSString class]] ? req[@"url"] : nil;
        NSURL *url = urlStr ? [NSURL URLWithString:urlStr] : nil;
        if (!url || !url.host || url.host.length == 0 || net_url_has_userinfo(urlStr, url)) {
            return net_copy_resp(net_encode_http_resp(NO, 0, @"", @"invalid url"), out_bytes, out_len);
        }
        if (!net_url_allowed(url, allowedHosts)) {
            return net_copy_resp(net_encode_http_resp(NO, 0, @"", @"url scheme or host not allowed"), out_bytes, out_len);
        }

        NSArray *headers = [req[@"headers"] isKindOfClass:[NSArray class]] ? req[@"headers"] : @[];
        NSArray *secretHeaders = [req[@"secret_headers"] isKindOfClass:[NSArray class]] ? req[@"secret_headers"] : @[];
        NSString *reqBody = [req[@"body"] isKindOfClass:[NSString class]] ? req[@"body"] : @"";

        int64_t timeoutMs = policyTimeoutMs;
        if ([req[@"timeout_ms"] isKindOfClass:[NSNumber class]]) {
            int64_t reqTimeout = [(NSNumber *)req[@"timeout_ms"] longLongValue];
            if (reqTimeout > 0 && reqTimeout < timeoutMs) timeoutMs = reqTimeout;
        }
        if (timeoutMs <= 0) timeoutMs = NET_HTTP_DEFAULT_TIMEOUT_MS;
        if (timeoutMs > NET_HTTP_MAX_TIMEOUT_MS) timeoutMs = NET_HTTP_MAX_TIMEOUT_MS;

        BOOL hasAuthOrCookie = NO;
        NSMutableArray<NSString *> *canonHeaders = [NSMutableArray array];
        NSCharacterSet *ctrlChars = [NSCharacterSet controlCharacterSet];
        for (id h in headers) {
            if (![h isKindOfClass:[NSDictionary class]]) continue;
            id nameObj = ((NSDictionary *)h)[@"name"];
            id valObj = ((NSDictionary *)h)[@"value"];
            if (![nameObj isKindOfClass:[NSString class]] || ![valObj isKindOfClass:[NSString class]]) continue;
            NSString *hname = (NSString *)nameObj;
            NSString *hval = (NSString *)valObj;
            if (hname.length == 0 ||
                [hname rangeOfCharacterFromSet:ctrlChars].location != NSNotFound ||
                [hval rangeOfCharacterFromSet:ctrlChars].location != NSNotFound) {
                return net_copy_resp(net_encode_http_resp(NO, 0, @"", @"invalid control character in header"), out_bytes, out_len);
            }
            if ([hval rangeOfString:@"{{secret:"].location != NSNotFound) {
                return net_copy_resp(net_encode_http_resp(NO, 0, @"", @"secret placeholder not allowed in plain headers"), out_bytes, out_len);
            }
            NSString *lower = [hname lowercaseString];
            if ([lower isEqualToString:@"authorization"] || [lower isEqualToString:@"cookie"]) {
                hasAuthOrCookie = YES;
            }
            [canonHeaders addObject:[NSString stringWithFormat:@"%lu:%@=%lu:%@",
                                     (unsigned long)lower.length, lower,
                                     (unsigned long)hval.length, hval]];
        }

        BOOL cacheEligible = [method isEqualToString:@"GET"] &&
                             cacheTtlS > 0 &&
                             secretHeaders.count == 0 &&
                             !hasAuthOrCookie;
        NSString *cacheKey = nil;
        if (cacheEligible) {
            [canonHeaders sortUsingSelector:@selector(compare:)];
            NSString *headersSig = [canonHeaders componentsJoinedByString:@";"];
            cacheKey = [NSString stringWithFormat:@"%lu:%@|%lu:%@|%lu:%@|%lu:%@|%lu:%@|%lu:%@",
                        (unsigned long)pluginId.length, pluginId,
                        (unsigned long)originStr.length, originStr,
                        (unsigned long)digest.length, digest,
                        (unsigned long)method.length, method,
                        (unsigned long)urlStr.length, urlStr,
                        (unsigned long)headersSig.length, headersSig];
            int64_t now = net_now_ms();
            uint32_t cachedStatus = 0;
            NSString *cachedBody = nil;
            pthread_mutex_lock(&g_net_mutex);
            SplatterNetCacheEntry *entry = g_net_cache ? g_net_cache[cacheKey] : nil;
            if (entry) {
                if (now < entry.expiresAtMs) {
                    cachedStatus = entry.status;
                    cachedBody = [[entry.body copy] autorelease];
                } else {
                    [g_net_cache removeObjectForKey:cacheKey];
                }
            }
            pthread_mutex_unlock(&g_net_mutex);
            if (cachedBody) {
                return net_copy_resp(net_encode_http_resp(YES, cachedStatus, cachedBody, @""), out_bytes, out_len);
            }
        }

        NSMutableURLRequest *urlReq = [NSMutableURLRequest requestWithURL:url];
        urlReq.HTTPMethod = method;
        urlReq.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        urlReq.HTTPShouldHandleCookies = NO;
        urlReq.timeoutInterval = (double)timeoutMs / 1000.0;

        for (id h in headers) {
            if (![h isKindOfClass:[NSDictionary class]]) continue;
            id nameObj = ((NSDictionary *)h)[@"name"];
            id valObj = ((NSDictionary *)h)[@"value"];
            if (![nameObj isKindOfClass:[NSString class]] || ![valObj isKindOfClass:[NSString class]]) continue;
            NSString *hname = (NSString *)nameObj;
            NSString *hval = (NSString *)valObj;
            if (hname.length == 0 ||
                [hname rangeOfString:@"\r"].location != NSNotFound ||
                [hname rangeOfString:@"\n"].location != NSNotFound ||
                [hval rangeOfString:@"\r"].location != NSNotFound ||
                [hval rangeOfString:@"\n"].location != NSNotFound) {
                continue;
            }
            [urlReq setValue:hval forHTTPHeaderField:hname];
        }

        // Substitute {{secret:<key>}} host-side directly into NSMutableURLRequest; never leak to worker.
        if (secretHeaders.count > 0) {
            NSString *kcService = [NSString stringWithFormat:@"org.blood-lang.splatter.plugin.%@.%@",
                                   originStr, pluginId];
            for (id h in secretHeaders) {
                if (![h isKindOfClass:[NSDictionary class]]) {
                    return net_copy_resp(net_encode_http_resp(NO, 0, @"", @"invalid secret_headers entry"), out_bytes, out_len);
                }
                id nameObj = ((NSDictionary *)h)[@"name"];
                id valObj = ((NSDictionary *)h)[@"value"];
                if (![nameObj isKindOfClass:[NSString class]] || ![valObj isKindOfClass:[NSString class]]) {
                    return net_copy_resp(net_encode_http_resp(NO, 0, @"", @"invalid secret_headers entry"), out_bytes, out_len);
                }
                NSString *hname = (NSString *)nameObj;
                NSString *templateVal = (NSString *)valObj;
                if (hname.length == 0 ||
                    [hname rangeOfString:@"\r"].location != NSNotFound ||
                    [hname rangeOfString:@"\n"].location != NSNotFound ||
                    [templateVal rangeOfString:@"\r"].location != NSNotFound ||
                    [templateVal rangeOfString:@"\n"].location != NSNotFound) {
                    return net_copy_resp(net_encode_http_resp(NO, 0, @"", @"invalid secret header characters"), out_bytes, out_len);
                }
                NSMutableString *resolved = [NSMutableString string];
                NSUInteger pos = 0;
                NSUInteger tlen = templateVal.length;
                BOOL replacedAny = NO;
                while (pos < tlen) {
                    NSRange open = [templateVal rangeOfString:@"{{secret:"
                                                      options:0
                                                        range:NSMakeRange(pos, tlen - pos)];
                    if (open.location == NSNotFound) {
                        [resolved appendString:[templateVal substringFromIndex:pos]];
                        break;
                    }
                    if (open.location > pos) {
                        [resolved appendString:[templateVal substringWithRange:NSMakeRange(pos, open.location - pos)]];
                    }
                    NSUInteger keyStart = NSMaxRange(open);
                    NSRange close = [templateVal rangeOfString:@"}}"
                                                       options:0
                                                         range:NSMakeRange(keyStart, tlen - keyStart)];
                    if (close.location == NSNotFound || close.location == keyStart) {
                        return net_copy_resp(net_encode_http_resp(NO, 0, @"", @"malformed secret placeholder"), out_bytes, out_len);
                    }
                    NSString *secretKey = [templateVal substringWithRange:NSMakeRange(keyStart, close.location - keyStart)];
                    if (!net_secret_binding_allowed(secretBindings, url.host, hname, secretKey)) {
                        return net_copy_resp(net_encode_http_resp(NO, 0, @"", @"secret key not bound for host and header"), out_bytes, out_len);
                    }
                    NSString *secretVal = net_keychain_secret(kcService, secretKey);
                    if (!secretVal) {
                        NSString *msg = [NSString stringWithFormat:@"missing secret '%@'", secretKey];
                        return net_copy_resp(net_encode_http_resp(NO, 0, @"", msg), out_bytes, out_len);
                    }
                    [resolved appendString:secretVal];
                    replacedAny = YES;
                    pos = NSMaxRange(close);
                }
                if (!replacedAny) {
                    return net_copy_resp(net_encode_http_resp(NO, 0, @"", @"secret header missing placeholder"), out_bytes, out_len);
                }
                [urlReq setValue:resolved forHTTPHeaderField:hname];
            }
        }

        if ([method isEqualToString:@"POST"] && reqBody.length > 0) {
            urlReq.HTTPBody = [reqBody dataUsingEncoding:NSUTF8StringEncoding];
        }

        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.URLCache = nil;
        cfg.HTTPCookieStorage = nil;
        cfg.HTTPShouldSetCookies = NO;
        cfg.URLCredentialStorage = nil;
        cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        cfg.timeoutIntervalForRequest = (double)timeoutMs / 1000.0;
        cfg.timeoutIntervalForResource = (double)timeoutMs / 1000.0;

        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        SplatterNetDelegate *delegate = [[[SplatterNetDelegate alloc] init] autorelease];
        delegate.allowedHosts = allowedHosts;
        delegate.originalScheme = url.scheme.lowercaseString;
        delegate.originalHost = url.host.lowercaseString;
        delegate.originalPort = net_effective_port(url);
        delegate.hasSecretHeaders = (secretHeaders.count > 0);
        delegate.doneSem = sem;

        NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg
                                                              delegate:delegate
                                                         delegateQueue:nil];
        NSURLSessionDataTask *task = [session dataTaskWithRequest:urlReq];

        pthread_mutex_lock(&g_net_mutex);
        if (g_net_gen != my_gen) {
            pthread_mutex_unlock(&g_net_mutex);
            [session invalidateAndCancel];
            dispatch_release(sem);
            return net_copy_resp(net_encode_http_resp(NO, 0, @"", @"cancelled"), out_bytes, out_len);
        }
        [g_net_active_task release];
        g_net_active_task = [task retain];
        pthread_mutex_unlock(&g_net_mutex);

        [task resume];

        dispatch_time_t waitDeadline = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeoutMs + 500) * NSEC_PER_MSEC);
        long timedOut = dispatch_semaphore_wait(sem, waitDeadline);
        if (timedOut != 0) {
            [task cancel];
            (void)dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC));
        }

        pthread_mutex_lock(&g_net_mutex);
        if (g_net_active_task == task) {
            [g_net_active_task release];
            g_net_active_task = nil;
        }
        int cancelled = (g_net_gen != my_gen);
        pthread_mutex_unlock(&g_net_mutex);

        [session finishTasksAndInvalidate];
        dispatch_release(sem);

        if (cancelled) {
            return net_copy_resp(net_encode_http_resp(NO, 0, @"", @"cancelled"), out_bytes, out_len);
        }
        if (delegate.redirectBlocked) {
            return net_copy_resp(net_encode_http_resp(NO, 0, @"", @"redirect blocked: host not allowed"), out_bytes, out_len);
        }
        if (delegate.bodyTooLarge) {
            return net_copy_resp(net_encode_http_resp(NO, 0, @"", @"response body exceeded 262144 byte limit"), out_bytes, out_len);
        }
        if (timedOut != 0) {
            return net_copy_resp(net_encode_http_resp(NO, 0, @"", @"request timed out"), out_bytes, out_len);
        }
        if (delegate.errorMessage) {
            return net_copy_resp(net_encode_http_resp(NO, 0, @"", delegate.errorMessage), out_bytes, out_len);
        }

        NSString *bodyStr = @"";
        if (delegate.receivedData.length > 0) {
            bodyStr = [[[NSString alloc] initWithData:delegate.receivedData
                                             encoding:NSUTF8StringEncoding] autorelease];
            if (!bodyStr) {
                return net_copy_resp(net_encode_http_resp(NO, 0, @"", @"response body is not valid UTF-8"), out_bytes, out_len);
            }
        }

        if (cacheEligible && cacheKey) {
            int64_t now = net_now_ms();
            int64_t ttlMs = cacheTtlS > 86400 ? 86400000 : cacheTtlS * 1000;
            SplatterNetCacheEntry *entry = [[[SplatterNetCacheEntry alloc] init] autorelease];
            entry.status = delegate.statusCode;
            entry.body = bodyStr;
            entry.expiresAtMs = now + ttlMs;

            pthread_mutex_lock(&g_net_mutex);
            if (!g_net_cache) {
                g_net_cache = [[NSMutableDictionary alloc] init];
            }
            if (g_net_cache.count >= NET_CACHE_MAX_ENTRIES) {
                NSMutableArray<NSString *> *expired = [NSMutableArray array];
                for (NSString *k in g_net_cache) {
                    if (g_net_cache[k].expiresAtMs <= now) [expired addObject:k];
                }
                [g_net_cache removeObjectsForKeys:expired];
                if (g_net_cache.count >= NET_CACHE_MAX_ENTRIES) {
                    [g_net_cache removeAllObjects];
                }
            }
            g_net_cache[cacheKey] = entry;
            pthread_mutex_unlock(&g_net_mutex);
        }

        return net_copy_resp(net_encode_http_resp(YES, delegate.statusCode, bodyStr, @""), out_bytes, out_len);
    }
}

static NetReply net_exchange(const uint8_t *request, size_t len, uint64_t my_gen) {
    @autoreleasepool {
        NetReply empty = {0, 0, my_gen};
        if (net_is_cancelled(my_gen)) return empty;

        NSDictionary<NSString *, NSDictionary *> *policyByPlugin = net_parse_launcher_policy(request, len);

        struct pollfd prior = {g_net_channel, POLLIN, 0};
        if (g_net_channel >= 0 && poll(&prior, 1, 0) > 0) net_stop_child();
        if (g_net_channel < 0 && net_start_child()) return empty;

        int64_t end = net_now_ms() + NET_EXCHANGE_DEADLINE_MS;
        if (net_write_all(request, len, end, my_gen) != 0) {
            net_stop_child();
            return empty;
        }

        for (;;) {
            uint8_t *line = NULL;
            size_t line_len = 0;
            if (net_read_line(end, my_gen, &line, &line_len) != 0) {
                net_stop_child();
                return empty;
            }
            if (line_len >= 12 && memcmp(line, "{\"http_req\":", 12) == 0) {
                uint8_t *resp_bytes = NULL;
                size_t resp_len = 0;
                int rc = net_handle_http_req(line, line_len, my_gen, policyByPlugin, &resp_bytes, &resp_len);
                free(line);
                if (rc != 0 || net_is_cancelled(my_gen) || !resp_bytes || resp_len == 0) {
                    free(resp_bytes);
                    net_stop_child();
                    return empty;
                }
                int wr = net_write_all(resp_bytes, resp_len, end, my_gen);
                free(resp_bytes);
                if (wr != 0) {
                    net_stop_child();
                    return empty;
                }
                continue;
            }
            NetReply reply = {line, line_len, my_gen};
            return reply;
        }
    }
}

static int net_ensure_init(void) {
    if (g_net_queue) return 0;
    if (pipe(g_net_ready) != 0) return -1;
    (void)fcntl(g_net_ready[0], F_SETFD, FD_CLOEXEC);
    (void)fcntl(g_net_ready[1], F_SETFD, FD_CLOEXEC);

    if (pipe(g_net_cancel) != 0) {
        close(g_net_ready[0]);
        close(g_net_ready[1]);
        g_net_ready[0] = g_net_ready[1] = -1;
        return -1;
    }
    (void)fcntl(g_net_cancel[0], F_SETFD, FD_CLOEXEC);
    (void)fcntl(g_net_cancel[1], F_SETFD, FD_CLOEXEC);
    (void)fcntl(g_net_cancel[0], F_SETFL, O_NONBLOCK);
    (void)fcntl(g_net_cancel[1], F_SETFL, O_NONBLOCK);

    g_net_queue = dispatch_queue_create("org.blood-lang.splatter.plugins.net", DISPATCH_QUEUE_SERIAL);
    g_net_idle = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, g_net_queue);
    dispatch_source_set_event_handler(g_net_idle, ^{ net_stop_child(); });
    dispatch_resume(g_net_idle);
    return 0;
}

int32_t splatter_mac_net_worker_submit(const uint8_t *data, size_t len) {
    if (!data || len == 0 || len >= NET_MAX_FRAME) return -1;
    if (net_ensure_init() != 0) return -1;

    uint8_t *copy = malloc(len + 1);
    if (!copy) return -1;
    memcpy(copy, data, len);
    copy[len] = '\n';

    pthread_mutex_lock(&g_net_mutex);
    g_net_gen += 1;
    uint64_t my_gen = g_net_gen;
    if (g_net_active_task) {
        [g_net_active_task cancel];
    }
    pthread_mutex_unlock(&g_net_mutex);

    free(g_net_received.bytes);
    g_net_received = (NetReply){0};
    net_signal_cancel_pipe();

    dispatch_async(g_net_queue, ^{
        net_drain_cancel_pipe();
        NetReply reply = net_exchange(copy, len + 1, my_gen);
        free(copy);
        dispatch_source_set_timer(g_net_idle,
                                  dispatch_time(DISPATCH_TIME_NOW, NET_IDLE_SEC * NSEC_PER_SEC),
                                  DISPATCH_TIME_FOREVER, 0);
        if (!net_is_cancelled(my_gen)) {
            ssize_t n;
            do { n = write(g_net_ready[1], &reply, sizeof(reply)); } while (n < 0 && errno == EINTR);
            if (n != sizeof(reply)) free(reply.bytes);
        } else {
            free(reply.bytes);
        }
    });
    return g_net_ready[0];
}

int32_t splatter_mac_net_worker_cancel(void) {
    pthread_mutex_lock(&g_net_mutex);
    g_net_gen += 1;
    if (g_net_active_task) {
        [g_net_active_task cancel];
    }
    pthread_mutex_unlock(&g_net_mutex);

    free(g_net_received.bytes);
    g_net_received = (NetReply){0};
    net_signal_cancel_pipe();
    return 1;
}

int64_t splatter_mac_net_worker_size(int32_t wait_ms) {
    if (g_net_received.bytes) return (int64_t)g_net_received.len;
    if (g_net_ready[0] < 0) return 0;

    int64_t deadline = wait_ms > 0 ? (net_now_ms() + wait_ms) : 0;
    for (;;) {
        int timeout = 0;
        if (wait_ms > 0) {
            int64_t left = deadline - net_now_ms();
            if (left <= 0) return 0;
            timeout = (int)left;
        }
        struct pollfd fd = {g_net_ready[0], POLLIN, 0};
        int pr = poll(&fd, 1, timeout);
        if (pr < 0 && errno == EINTR) continue;
        if (pr <= 0) return 0;

        NetReply next = {0};
        ssize_t n;
        do { n = read(g_net_ready[0], &next, sizeof(next)); } while (n < 0 && errno == EINTR);
        if (n != sizeof(next)) {
            free(next.bytes);
            return -1;
        }
        pthread_mutex_lock(&g_net_mutex);
        int current = (next.gen == g_net_gen);
        pthread_mutex_unlock(&g_net_mutex);
        if (!current) {
            free(next.bytes);
            if (wait_ms <= 0) continue;
            continue;
        }
        if (!next.bytes) return -1;
        g_net_received = next;
        return (int64_t)g_net_received.len;
    }
}

int32_t splatter_mac_net_worker_take(uint8_t *dst, size_t len) {
    int ok = g_net_received.bytes && len == g_net_received.len;
    if (ok && dst && len > 0) memcpy(dst, g_net_received.bytes, len);
    free(g_net_received.bytes);
    g_net_received = (NetReply){0};
    return ok ? 1 : 0;
}

int32_t splatter_mac_net_cache_clear(void) {
    @autoreleasepool {
        pthread_mutex_lock(&g_net_mutex);
        [g_net_cache removeAllObjects];
        pthread_mutex_unlock(&g_net_mutex);
        return 1;
    }
}
