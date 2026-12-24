#include <dispatch/dispatch.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

enum {
    CTL_MAX_FRAME = 1024 * 1024,
    CTL_IO_MS = 5000,
    CTL_WAIT_SEC = 10
};

static dispatch_queue_t g_ctl_queue = NULL;
static dispatch_source_t g_ctl_source = NULL;
static int g_ctl_listen = -1;
static int g_ctl_ready[2] = {-1, -1};
static char g_ctl_path[PATH_MAX];

static pthread_mutex_t g_ctl_mutex = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_ctl_cond = PTHREAD_COND_INITIALIZER;
static int g_ctl_closed = 0;

static uint8_t *g_ctl_req_bytes = NULL;
static size_t g_ctl_req_len = 0;

static uint8_t *g_ctl_reply_bytes = NULL;
static size_t g_ctl_reply_len = 0;
static int g_ctl_reply_ready = 0;

static uint8_t *g_ctl_client_bytes = NULL;
static size_t g_ctl_client_len = 0;

static int64_t ctl_now_ms(void) {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1000000;
}

static int ctl_wait_fd(int fd, short events, int64_t end_ms) {
    struct pollfd pfd = {fd, events, 0};
    for (;;) {
        int64_t left = end_ms - ctl_now_ms();
        if (left <= 0) return 0;
        int n = poll(&pfd, 1, (int)left);
        if (n < 0 && errno == EINTR) continue;
        return n > 0 && (pfd.revents & (events | POLLHUP));
    }
}

static int ctl_mkdir_parent(const char *path) {
    char tmp[PATH_MAX];
    size_t len = strlen(path);
    if (len == 0 || len >= sizeof(tmp)) return -1;
    memcpy(tmp, path, len + 1);
    char *slash = strrchr(tmp, '/');
    if (!slash || slash == tmp) return 0;
    *slash = '\0';
    struct stat st;
    if (stat(tmp, &st) == 0 && S_ISDIR(st.st_mode)) return 0;
    for (char *p = tmp + 1; *p; p++) {
        if (*p == '/') {
            *p = '\0';
            if (stat(tmp, &st) != 0 || !S_ISDIR(st.st_mode)) {
                if (mkdir(tmp, 0700) != 0 && errno != EEXIST) return -1;
            }
            *p = '/';
        }
    }
    if (stat(tmp, &st) != 0 || !S_ISDIR(st.st_mode)) {
        if (mkdir(tmp, 0700) != 0 && errno != EEXIST) return -1;
    }
    return 0;
}

static int ctl_read_line(int fd, int64_t deadline_ms, uint8_t **out_bytes, size_t *out_len) {
    size_t cap = 4096;
    size_t len = 0;
    uint8_t *buf = malloc(cap);
    if (!buf) return -1;
    while (ctl_wait_fd(fd, POLLIN, deadline_ms)) {
        ssize_t n = read(fd, buf + len, cap - len);
        if (n < 0 && (errno == EAGAIN || errno == EINTR)) continue;
        if (n < 0) {
            free(buf);
            return -1;
        }
        if (n == 0) {
            if (len > 0) {
                *out_bytes = buf;
                *out_len = len;
                return 0;
            }
            free(buf);
            return -1;
        }
        const uint8_t *nl = memchr(buf + len, '\n', (size_t)n);
        len += (size_t)n;
        if (nl) {
            *out_bytes = buf;
            *out_len = (size_t)(nl - buf);
            return 0;
        }
        if (len == cap) {
            if (cap >= CTL_MAX_FRAME) {
                free(buf);
                return -1;
            }
            cap *= 2;
            if (cap > CTL_MAX_FRAME) cap = CTL_MAX_FRAME;
            uint8_t *grown = realloc(buf, cap);
            if (!grown) {
                free(buf);
                return -1;
            }
            buf = grown;
        }
    }
    free(buf);
    return -1;
}

static int ctl_write_all(int fd, const uint8_t *data, size_t len, int64_t deadline_ms) {
    while (len > 0) {
        if (!ctl_wait_fd(fd, POLLOUT, deadline_ms)) return -1;
        ssize_t n = write(fd, data, len);
        if (n < 0 && (errno == EAGAIN || errno == EINTR)) continue;
        if (n <= 0) return -1;
        data += (size_t)n;
        len -= (size_t)n;
    }
    return 0;
}

static void ctl_handle_client(int client_fd) {
    int yes = 1;
    (void)setsockopt(client_fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
    (void)fcntl(client_fd, F_SETFL, O_NONBLOCK);
    (void)fcntl(client_fd, F_SETFD, FD_CLOEXEC);

    uint8_t *req_bytes = NULL;
    size_t req_len = 0;
    if (ctl_read_line(client_fd, ctl_now_ms() + CTL_IO_MS, &req_bytes, &req_len) != 0 || req_len == 0) {
        free(req_bytes);
        close(client_fd);
        return;
    }

    pthread_mutex_lock(&g_ctl_mutex);
    if (g_ctl_closed) {
        pthread_mutex_unlock(&g_ctl_mutex);
        free(req_bytes);
        close(client_fd);
        return;
    }
    free(g_ctl_req_bytes);
    g_ctl_req_bytes = req_bytes;
    g_ctl_req_len = req_len;
    free(g_ctl_reply_bytes);
    g_ctl_reply_bytes = NULL;
    g_ctl_reply_len = 0;
    g_ctl_reply_ready = 0;

    if (g_ctl_ready[1] >= 0) {
        uint8_t wake = 'C';
        ssize_t wn;
        do { wn = write(g_ctl_ready[1], &wake, 1); } while (wn < 0 && errno == EINTR);
    }

    struct timeval tv;
    gettimeofday(&tv, NULL);
    struct timespec ts;
    ts.tv_sec = tv.tv_sec + CTL_WAIT_SEC;
    ts.tv_nsec = tv.tv_usec * 1000;

    while (!g_ctl_reply_ready && !g_ctl_closed) {
        int rc = pthread_cond_timedwait(&g_ctl_cond, &g_ctl_mutex, &ts);
        if (rc == ETIMEDOUT) break;
    }

    uint8_t *reply_bytes = g_ctl_reply_bytes;
    size_t reply_len = g_ctl_reply_len;
    g_ctl_reply_bytes = NULL;
    g_ctl_reply_len = 0;
    g_ctl_reply_ready = 0;
    if (!reply_bytes) {
        free(g_ctl_req_bytes);
        g_ctl_req_bytes = NULL;
        g_ctl_req_len = 0;
    }
    pthread_mutex_unlock(&g_ctl_mutex);

    const char *fallback = "{\"ok\":false,\"error\":\"timeout waiting for launcher\"}";
    const uint8_t *out = reply_bytes ? reply_bytes : (const uint8_t *)fallback;
    size_t out_len = reply_bytes ? reply_len : strlen(fallback);
    int64_t end = ctl_now_ms() + CTL_IO_MS;
    if (ctl_write_all(client_fd, out, out_len, end) == 0) {
        uint8_t nl = '\n';
        (void)ctl_write_all(client_fd, &nl, 1, end);
    }
    free(reply_bytes);
    close(client_fd);
}

int32_t splatter_mac_ctl_close(void) {
    pthread_mutex_lock(&g_ctl_mutex);
    g_ctl_closed = 1;
    pthread_cond_broadcast(&g_ctl_cond);
    pthread_mutex_unlock(&g_ctl_mutex);

    if (g_ctl_source) {
        dispatch_source_cancel(g_ctl_source);
        g_ctl_source = NULL;
    }
    if (g_ctl_queue) {
        dispatch_sync(g_ctl_queue, ^{});
        g_ctl_queue = NULL;
    }
    if (g_ctl_listen >= 0) {
        close(g_ctl_listen);
        g_ctl_listen = -1;
    }
    if (g_ctl_ready[0] >= 0) {
        close(g_ctl_ready[0]);
        g_ctl_ready[0] = -1;
    }
    if (g_ctl_ready[1] >= 0) {
        close(g_ctl_ready[1]);
        g_ctl_ready[1] = -1;
    }
    if (g_ctl_path[0] != '\0') {
        unlink(g_ctl_path);
        g_ctl_path[0] = '\0';
    }

    pthread_mutex_lock(&g_ctl_mutex);
    free(g_ctl_req_bytes);
    g_ctl_req_bytes = NULL;
    g_ctl_req_len = 0;
    free(g_ctl_reply_bytes);
    g_ctl_reply_bytes = NULL;
    g_ctl_reply_len = 0;
    g_ctl_reply_ready = 0;
    g_ctl_closed = 0;
    pthread_mutex_unlock(&g_ctl_mutex);
    return 0;
}

int32_t splatter_mac_ctl_open(const uint8_t *path_ptr, size_t path_len) {
    if (!path_ptr || path_len == 0 || path_len >= sizeof(((struct sockaddr_un *)0)->sun_path)) {
        return -1;
    }
    if (g_ctl_listen >= 0) {
        return g_ctl_ready[0];
    }

    char path[PATH_MAX];
    memcpy(path, path_ptr, path_len);
    path[path_len] = '\0';

    if (ctl_mkdir_parent(path) != 0) return -1;

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    memcpy(addr.sun_path, path, path_len + 1);

    int probe = socket(AF_UNIX, SOCK_STREAM, 0);
    if (probe >= 0) {
        if (connect(probe, (struct sockaddr *)&addr, sizeof(addr)) == 0) {
            close(probe);
            return -1;
        }
        close(probe);
    }
    (void)unlink(path);

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    if (fcntl(fd, F_SETFD, FD_CLOEXEC) != 0 || fcntl(fd, F_SETFL, O_NONBLOCK) != 0) {
        close(fd);
        return -1;
    }
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return -1;
    }
    // Owner-only permissions so only the local user can drive the launcher.
    (void)chmod(path, 0600);
    if (listen(fd, 8) != 0) {
        close(fd);
        unlink(path);
        return -1;
    }

    if (pipe(g_ctl_ready) != 0) {
        close(fd);
        unlink(path);
        return -1;
    }
    (void)fcntl(g_ctl_ready[0], F_SETFD, FD_CLOEXEC);
    (void)fcntl(g_ctl_ready[1], F_SETFD, FD_CLOEXEC);
    (void)fcntl(g_ctl_ready[0], F_SETFL, O_NONBLOCK);
    (void)fcntl(g_ctl_ready[1], F_SETFL, O_NONBLOCK);

    g_ctl_listen = fd;
    memcpy(g_ctl_path, path, path_len + 1);
    pthread_mutex_lock(&g_ctl_mutex);
    g_ctl_closed = 0;
    pthread_mutex_unlock(&g_ctl_mutex);

    g_ctl_queue = dispatch_queue_create("org.blood-lang.splatter.control", DISPATCH_QUEUE_SERIAL);
    g_ctl_source = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)g_ctl_listen, 0, g_ctl_queue);
    dispatch_source_set_event_handler(g_ctl_source, ^{
        for (;;) {
            int client = accept(g_ctl_listen, NULL, NULL);
            if (client < 0) {
                if (errno == EINTR) continue;
                break;
            }
            ctl_handle_client(client);
        }
    });
    dispatch_resume(g_ctl_source);
    return g_ctl_ready[0];
}

int64_t splatter_mac_ctl_size(void) {
    if (g_ctl_ready[0] >= 0) {
        uint8_t drain[64];
        while (read(g_ctl_ready[0], drain, sizeof(drain)) > 0) {}
    }
    pthread_mutex_lock(&g_ctl_mutex);
    size_t len = g_ctl_req_bytes ? g_ctl_req_len : 0;
    pthread_mutex_unlock(&g_ctl_mutex);
    return (int64_t)len;
}

int32_t splatter_mac_ctl_take(uint8_t *dst, size_t len) {
    int ok = 0;
    pthread_mutex_lock(&g_ctl_mutex);
    if (g_ctl_req_bytes && len == g_ctl_req_len) {
        memcpy(dst, g_ctl_req_bytes, len);
        ok = 1;
    }
    free(g_ctl_req_bytes);
    g_ctl_req_bytes = NULL;
    g_ctl_req_len = 0;
    pthread_mutex_unlock(&g_ctl_mutex);
    return ok;
}

int32_t splatter_mac_ctl_reply(const uint8_t *src, size_t len) {
    if (!src || len == 0 || len > CTL_MAX_FRAME) return 0;
    uint8_t *copy = malloc(len);
    if (!copy) return 0;
    memcpy(copy, src, len);

    pthread_mutex_lock(&g_ctl_mutex);
    free(g_ctl_reply_bytes);
    g_ctl_reply_bytes = copy;
    g_ctl_reply_len = len;
    g_ctl_reply_ready = 1;
    pthread_cond_signal(&g_ctl_cond);
    pthread_mutex_unlock(&g_ctl_mutex);
    return 1;
}

int64_t splatter_mac_ctl_send(const uint8_t *path_ptr, size_t path_len, const uint8_t *req_ptr, size_t req_len) {
    free(g_ctl_client_bytes);
    g_ctl_client_bytes = NULL;
    g_ctl_client_len = 0;

    if (!path_ptr || path_len == 0 || path_len >= sizeof(((struct sockaddr_un *)0)->sun_path)) {
        return -1;
    }
    if (!req_ptr || req_len == 0 || req_len >= CTL_MAX_FRAME) {
        return -2;
    }

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -3;
    int yes = 1;
    (void)setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    memcpy(addr.sun_path, path_ptr, path_len);
    addr.sun_path[path_len] = '\0';

    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return -4;
    }
    (void)fcntl(fd, F_SETFL, O_NONBLOCK);

    int64_t end = ctl_now_ms() + (CTL_WAIT_SEC + 2) * 1000;
    if (ctl_write_all(fd, req_ptr, req_len, end) != 0) {
        close(fd);
        return -5;
    }
    uint8_t nl = '\n';
    if (ctl_write_all(fd, &nl, 1, end) != 0) {
        close(fd);
        return -5;
    }

    uint8_t *resp = NULL;
    size_t resp_len = 0;
    int rc = ctl_read_line(fd, end, &resp, &resp_len);
    close(fd);
    if (rc != 0 || !resp) {
        free(resp);
        return -6;
    }
    g_ctl_client_bytes = resp;
    g_ctl_client_len = resp_len;
    return (int64_t)resp_len;
}

int32_t splatter_mac_ctl_send_take(uint8_t *dst, size_t len) {
    int ok = g_ctl_client_bytes && len == g_ctl_client_len;
    if (ok) memcpy(dst, g_ctl_client_bytes, len);
    free(g_ctl_client_bytes);
    g_ctl_client_bytes = NULL;
    g_ctl_client_len = 0;
    return ok;
}
