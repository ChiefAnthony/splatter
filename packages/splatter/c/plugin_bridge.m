#include <dispatch/dispatch.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <poll.h>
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
enum { MAX_FRAME = 8 * 1024 * 1024, DEADLINE_MS = 5000, IDLE_SEC = 30 };

// Only the serial queue touches the child. Shell.fd watches a stable completion
// pipe, even when a failed or idle child is replaced with a different socket.
static dispatch_queue_t queue;
static dispatch_source_t idle;
static int ready[2] = {-1, -1};
static int channel = -1;
static pid_t child = -1;

typedef struct {
    uint8_t *bytes;
    size_t len;
} Reply;

static void stop_child(void) {
    if (channel >= 0) close(channel);
    channel = -1;
    if (child > 0) {
        kill(child, SIGKILL);
        while (waitpid(child, NULL, 0) < 0 && errno == EINTR) {}
        child = -1;
    }
}

static int helper_path(char resolved[PATH_MAX]) {
    char path[PATH_MAX];
    uint32_t cap = sizeof(path);
    if (_NSGetExecutablePath(path, &cap) || !realpath(path, resolved)) return -1;
    char *name = strrchr(resolved, '/');
    if (!name || (name - resolved) + sizeof("/splatter-worker") > PATH_MAX) return -1;
    strcpy(name, "/splatter-worker");
    return access(resolved, X_OK);
}

int32_t splatter_mac_worker_available(void) {
    char path[PATH_MAX];
    return helper_path(path) == 0;
}

static int start_child(void) {
    char resolved[PATH_MAX];
    if (helper_path(resolved)) return -1;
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
            channel = pair[0];
            child = pid;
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

static int64_t now_ms(void) {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1000000;
}

static int available(short events, int64_t end) {
    struct pollfd fd = {channel, events, 0};
    for (;;) {
        int64_t left = end - now_ms();
        if (left <= 0) return 0;
        int n = poll(&fd, 1, (int)left);
        if (n < 0 && errno == EINTR) continue;
        return n > 0 && (fd.revents & events);
    }
}

static Reply exchange(const uint8_t *request, size_t len) {
    struct pollfd prior = {channel, POLLIN, 0};
    if (channel >= 0 && poll(&prior, 1, 0) > 0) stop_child();
    if (channel < 0 && start_child()) return (Reply){0};
    int64_t end = now_ms() + DEADLINE_MS;
    Reply reply = {0};
    while (len) {
        if (!available(POLLOUT, end)) goto failed;
        ssize_t n = write(channel, request, len);
        if (n < 0 && (errno == EAGAIN || errno == EINTR)) continue;
        if (n <= 0) goto failed;
        request += n;
        len -= n;
    }
    size_t cap = 4096;
    reply.bytes = malloc(cap);
    if (!reply.bytes) goto failed;
    while (available(POLLIN, end)) {
        ssize_t n = read(channel, reply.bytes + reply.len, cap - reply.len);
        if (n < 0 && (errno == EAGAIN || errno == EINTR)) continue;
        if (n <= 0) goto failed;
        const uint8_t *nl = memchr(reply.bytes + reply.len, '\n', n);
        reply.len += n;
        if (nl) {
            if (nl != reply.bytes + reply.len - 1 || reply.len == 1) goto failed;
            return reply;
        }
        if (reply.len == cap) {
            if (cap == MAX_FRAME) goto failed;
            cap *= 2;
            void *grown = realloc(reply.bytes, cap);
            if (!grown) goto failed;
            reply.bytes = grown;
        }
    }
failed:
    free(reply.bytes);
    stop_child();
    return (Reply){0};
}

int32_t splatter_mac_worker_submit(const uint8_t *data, size_t len) {
    if (!len || len >= MAX_FRAME) return -1;
    if (!queue) {
        if (pipe(ready)) return -1;
        fcntl(ready[0], F_SETFD, FD_CLOEXEC);
        fcntl(ready[1], F_SETFD, FD_CLOEXEC);
        queue = dispatch_queue_create("org.blood-lang.splatter.plugins", DISPATCH_QUEUE_SERIAL);
        idle = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
        dispatch_source_set_event_handler(idle, ^{ stop_child(); });
        dispatch_resume(idle);
    }
    uint8_t *copy = malloc(len + 1);
    if (!copy) return -1;
    memcpy(copy, data, len);
    copy[len] = '\n';
    dispatch_async(queue, ^{
        Reply reply = exchange(copy, len + 1);
        free(copy);
        dispatch_source_set_timer(idle, dispatch_time(DISPATCH_TIME_NOW, IDLE_SEC * NSEC_PER_SEC),
                                  DISPATCH_TIME_FOREVER, 0);
        ssize_t n;
        do { n = write(ready[1], &reply, sizeof(reply)); } while (n < 0 && errno == EINTR);
        if (n != sizeof(reply)) free(reply.bytes);
    });
    return ready[0];
}

// A single request can be outstanding. Only the UI consumes the reply.
static Reply received;

int64_t splatter_mac_worker_size(int32_t wait_ms) {
    if (received.bytes) return received.len;
    struct pollfd fd = {ready[0], POLLIN, 0};
    if (poll(&fd, 1, wait_ms) <= 0) return 0;
    ssize_t n;
    do { n = read(ready[0], &received, sizeof(received)); } while (n < 0 && errno == EINTR);
    if (n != sizeof(received) || !received.bytes) return -1;
    return received.len;
}

int32_t splatter_mac_worker_take(uint8_t *dst, size_t len) {
    int ok = received.bytes && len == received.len;
    if (ok) memcpy(dst, received.bytes, len);
    free(received.bytes);
    received = (Reply){0};
    return ok;
}
