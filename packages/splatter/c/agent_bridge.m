#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern char **environ;

enum {
    AGENT_MAX_OUTPUT = 512 * 1024,
    AGENT_DEADLINE_MS = 600 * 1000
};

typedef struct {
    uint8_t *bytes;
    size_t len;
    int32_t exit_code;
    uint64_t gen;
} AgentReply;

static dispatch_queue_t g_agent_queue = NULL;
static int g_agent_ready[2] = {-1, -1};
static pthread_mutex_t g_agent_mutex = PTHREAD_MUTEX_INITIALIZER;
static uint64_t g_agent_gen = 0;
static pid_t g_agent_pid = -1;
static AgentReply g_agent_received = {0};
static int g_agent_has_received = 0;
static uint8_t *g_agent_live_bytes = NULL;
static size_t g_agent_live_len = 0;

static int64_t agent_now_ms(void) {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1000000;
}

static char *agent_copy_str(const uint8_t *ptr, size_t len) {
    char *out = malloc(len + 1);
    if (!out) return NULL;
    if (len > 0 && ptr) memcpy(out, ptr, len);
    out[len] = '\0';
    return out;
}

static int agent_is_exec(const char *path) {
    struct stat st;
    if (!path || path[0] == '\0') return 0;
    if (stat(path, &st) != 0) return 0;
    if (!S_ISREG(st.st_mode)) return 0;
    return access(path, X_OK) == 0;
}

static int agent_search_path(const char *name, char resolved[PATH_MAX]) {
    const char *path_env = getenv("PATH");
    if (!path_env || !name || name[0] == '\0') return -1;
    const char *p = path_env;
    while (*p) {
        const char *colon = strchr(p, ':');
        size_t dir_len = colon ? (size_t)(colon - p) : strlen(p);
        if (dir_len > 0 && dir_len + 1 + strlen(name) < PATH_MAX) {
            memcpy(resolved, p, dir_len);
            resolved[dir_len] = '/';
            strcpy(resolved + dir_len + 1, name);
            if (agent_is_exec(resolved)) return 0;
        }
        if (!colon) break;
        p = colon + 1;
    }
    return -1;
}

static int agent_resolve_bin(const char *override_cmd, char resolved[PATH_MAX]) {
    if (override_cmd && override_cmd[0] != '\0') {
        if (strchr(override_cmd, '/')) {
            if (strlen(override_cmd) < PATH_MAX && agent_is_exec(override_cmd)) {
                strcpy(resolved, override_cmd);
                return 0;
            }
            return -1;
        }
        return agent_search_path(override_cmd, resolved);
    }

    const char *env_cmd = getenv("SPLATTER_AGENT_CMD");
    if (env_cmd && env_cmd[0] != '\0') {
        if (strchr(env_cmd, '/')) {
            if (strlen(env_cmd) < PATH_MAX && agent_is_exec(env_cmd)) {
                strcpy(resolved, env_cmd);
                return 0;
            }
        } else if (agent_search_path(env_cmd, resolved) == 0) {
            return 0;
        }
    }

    const char *home = getenv("HOME");
    if (home && home[0] != '\0') {
        int n = snprintf(resolved, PATH_MAX, "%s/.opencode/bin/opencode", home);
        if (n > 0 && n < PATH_MAX && agent_is_exec(resolved)) return 0;
    }

    const char *fallbacks[] = {
        "/opt/homebrew/bin/opencode",
        "/usr/local/bin/opencode",
        NULL
    };
    for (int i = 0; fallbacks[i]; i++) {
        if (agent_is_exec(fallbacks[i])) {
            strcpy(resolved, fallbacks[i]);
            return 0;
        }
    }
    return agent_search_path("opencode", resolved);
}

static char **agent_build_env(void) {
    size_t count = 0;
    while (environ && environ[count]) count++;
    char **envp = calloc(count + 2, sizeof(char *));
    if (!envp) return NULL;

    const char *home = getenv("HOME");
    char extra_path[PATH_MAX * 2];
    if (home && home[0] != '\0') {
        snprintf(extra_path, sizeof(extra_path), "%s/.opencode/bin:%s/.blood/bin:/opt/homebrew/bin:/usr/local/bin", home, home);
    } else {
        snprintf(extra_path, sizeof(extra_path), "/opt/homebrew/bin:/usr/local/bin");
    }

    size_t out_i = 0;
    int saw_path = 0;
    for (size_t i = 0; i < count; i++) {
        if (strncmp(environ[i], "PATH=", 5) == 0) {
            saw_path = 1;
            const char *old_path = environ[i] + 5;
            size_t total = 5 + strlen(extra_path) + 1 + strlen(old_path) + 1;
            char *joined = malloc(total);
            if (joined) {
                snprintf(joined, total, "PATH=%s:%s", extra_path, old_path);
                envp[out_i++] = joined;
            }
        } else {
            char *dup = strdup(environ[i]);
            if (dup) envp[out_i++] = dup;
        }
    }
    if (!saw_path) {
        size_t total = 5 + strlen(extra_path) + strlen(":/usr/bin:/bin:/usr/sbin:/sbin") + 1;
        char *joined = malloc(total);
        if (joined) {
            snprintf(joined, total, "PATH=%s:/usr/bin:/bin:/usr/sbin:/sbin", extra_path);
            envp[out_i++] = joined;
        }
    }
    envp[out_i] = NULL;
    return envp;
}

static void agent_free_env(char **envp) {
    if (!envp) return;
    for (size_t i = 0; envp[i]; i++) free(envp[i]);
    free(envp);
}

static size_t agent_strip_ansi(uint8_t *buf, size_t len) {
    size_t r = 0;
    size_t w = 0;
    while (r < len) {
        if (buf[r] == 0x1B && r + 1 < len && buf[r + 1] == '[') {
            r += 2;
            while (r < len && !(buf[r] >= 0x40 && buf[r] <= 0x7E)) r++;
            if (r < len) r++;
        } else if (buf[r] == '\r') {
            r++;
        } else {
            buf[w++] = buf[r++];
        }
    }
    return w;
}

static void agent_kill_active_locked(void) {
    if (g_agent_pid > 0) {
        kill(-g_agent_pid, SIGTERM);
    }
}

int32_t splatter_mac_agent_available(const uint8_t *cmd_ptr, size_t cmd_len) {
    char *cmd = agent_copy_str(cmd_ptr, cmd_len);
    char resolved[PATH_MAX];
    int ok = agent_resolve_bin(cmd, resolved) == 0 ? 1 : 0;
    free(cmd);
    return ok;
}

int32_t splatter_mac_agent_cancel(void) {
    pthread_mutex_lock(&g_agent_mutex);
    g_agent_gen += 1;
    free(g_agent_live_bytes);
    g_agent_live_bytes = NULL;
    g_agent_live_len = 0;
    agent_kill_active_locked();
    pthread_mutex_unlock(&g_agent_mutex);
    return 1;
}

static int agent_append_sbpl_str(char **buf, size_t *len, size_t *cap, const char *s) {
    size_t slen = strlen(s);
    if (*len + slen + 1 > *cap) {
        size_t next = (*cap == 0) ? 1024 : *cap * 2;
        while (next < *len + slen + 1) next *= 2;
        char *grown = realloc(*buf, next);
        if (!grown) return -1;
        *buf = grown;
        *cap = next;
    }
    memcpy(*buf + *len, s, slen);
    *len += slen;
    (*buf)[*len] = '\0';
    return 0;
}

static int agent_append_sbpl_path_expr(char **buf, size_t *len, size_t *cap, const char *kind, const char *raw_path) {
    if (!raw_path || raw_path[0] == '\0') return 0;
    size_t plen = strlen(raw_path);
    while (plen > 1 && raw_path[plen - 1] == '/') plen -= 1;

    if (agent_append_sbpl_str(buf, len, cap, " (") != 0 ||
        agent_append_sbpl_str(buf, len, cap, kind) != 0 ||
        agent_append_sbpl_str(buf, len, cap, " \"") != 0) return -1;
    for (size_t i = 0; i < plen; i++) {
        char c = raw_path[i];
        if (c == '"' || c == '\\') {
            char esc[3] = {'\\', c, '\0'};
            if (agent_append_sbpl_str(buf, len, cap, esc) != 0) return -1;
        } else {
            char ch[2] = {c, '\0'};
            if (agent_append_sbpl_str(buf, len, cap, ch) != 0) return -1;
        }
    }
    return agent_append_sbpl_str(buf, len, cap, "\")");
}

static int agent_append_sbpl_subpath(char **buf, size_t *len, size_t *cap, const char *raw_path) {
    return agent_append_sbpl_path_expr(buf, len, cap, "subpath", raw_path);
}

static int agent_append_sbpl_literal(char **buf, size_t *len, size_t *cap, const char *raw_path) {
    return agent_append_sbpl_path_expr(buf, len, cap, "literal", raw_path);
}

static int agent_append_home_variants(char **buf, size_t *len, size_t *cap, const char *kind, const char *home, const char *real_home, const char *rel) {
    char p[PATH_MAX];
    int n = snprintf(p, sizeof(p), "%s/%s", home, rel);
    if (n > 0 && (size_t)n < sizeof(p)) {
        if (agent_append_sbpl_path_expr(buf, len, cap, kind, p) != 0) return -1;
    }
    if (real_home && real_home[0] != '\0' && strcmp(real_home, home) != 0) {
        n = snprintf(p, sizeof(p), "%s/%s", real_home, rel);
        if (n > 0 && (size_t)n < sizeof(p)) {
            if (agent_append_sbpl_path_expr(buf, len, cap, kind, p) != 0) return -1;
        }
    }
    return 0;
}

static int agent_write_deny_opencode_json(const char *stage_dir) {
    char cfg_path[PATH_MAX];
    int n = snprintf(cfg_path, sizeof(cfg_path), "%s/opencode.json", stage_dir);
    if (n <= 0 || (size_t)n >= sizeof(cfg_path)) return -1;
    struct stat lst;
    if (lstat(cfg_path, &lst) == 0) {
        if (S_ISLNK(lst.st_mode) || !S_ISREG(lst.st_mode)) {
            return -1;
        }
        if (unlink(cfg_path) != 0) {
            return -1;
        }
    } else if (errno != ENOENT) {
        return -1;
    }
    int fd = open(cfg_path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0400);
    if (fd < 0) return -1;
    const char *body = "{\"permission\":{\"*\":\"deny\"}}\n";
    size_t blen = strlen(body);
    size_t off = 0;
    while (off < blen) {
        ssize_t w = write(fd, body + off, blen - off);
        if (w < 0 && errno == EINTR) continue;
        if (w <= 0) {
            close(fd);
            return -1;
        }
        off += (size_t)w;
    }
    (void)fchmod(fd, 0400);
    return close(fd) == 0 ? 0 : -1;
}

static char *agent_build_sandbox_profile(const char *stage_dir, const char *real_stage) {
    char *buf = NULL;
    size_t len = 0;
    size_t cap = 0;
    // Deny all file writes globally, then allow only the isolated stage dir and narrow OpenCode state dirs.
    if (agent_append_sbpl_str(&buf, &len, &cap, "(version 1)\n(allow default)\n(deny file-write*)\n") != 0) {
        free(buf);
        return NULL;
    }

    const char *home = getenv("HOME");
    char real_home[PATH_MAX];
    real_home[0] = '\0';
    if (home && home[0] != '\0') {
        (void)realpath(home, real_home);
    }

    if (agent_append_sbpl_str(&buf, &len, &cap, "(allow file-write*") != 0 ||
        agent_append_sbpl_literal(&buf, &len, &cap, "/dev/null") != 0 ||
        agent_append_sbpl_literal(&buf, &len, &cap, "/dev/tty") != 0 ||
        agent_append_sbpl_literal(&buf, &len, &cap, "/dev/dtracehelper") != 0 ||
        agent_append_sbpl_subpath(&buf, &len, &cap, stage_dir) != 0) {
        free(buf);
        return NULL;
    }
    if (real_stage && real_stage[0] != '\0' && strcmp(real_stage, stage_dir) != 0) {
        if (agent_append_sbpl_subpath(&buf, &len, &cap, real_stage) != 0) {
            free(buf);
            return NULL;
        }
    }

    // Allow only narrow OpenCode cache/state dirs (never ~/.opencode/bin, /tmp, or arbitrary paths).
    if (home && home[0] != '\0') {
        const char *write_dirs[] = {
            ".cache/opencode",
            ".local/share/opencode",
            ".local/state/opencode",
            NULL
        };
        for (int i = 0; write_dirs[i]; i++) {
            if (agent_append_home_variants(&buf, &len, &cap, "subpath", home, real_home, write_dirs[i]) != 0) {
                free(buf);
                return NULL;
            }
        }
    }
    if (agent_append_sbpl_str(&buf, &len, &cap, ")\n") != 0) {
        free(buf);
        return NULL;
    }

    // Protect stage_dir/opencode.json and ~/.local/share/opencode/auth.json from modification.
    char cfg_stage[PATH_MAX];
    int n1 = snprintf(cfg_stage, sizeof(cfg_stage), "%s/opencode.json", stage_dir);
    if (n1 <= 0 || (size_t)n1 >= sizeof(cfg_stage) ||
        agent_append_sbpl_str(&buf, &len, &cap, "(deny file-write*") != 0 ||
        agent_append_sbpl_literal(&buf, &len, &cap, cfg_stage) != 0) {
        free(buf);
        return NULL;
    }
    if (real_stage && real_stage[0] != '\0' && strcmp(real_stage, stage_dir) != 0) {
        char cfg_real[PATH_MAX];
        int n2 = snprintf(cfg_real, sizeof(cfg_real), "%s/opencode.json", real_stage);
        if (n2 > 0 && (size_t)n2 < sizeof(cfg_real)) {
            if (agent_append_sbpl_literal(&buf, &len, &cap, cfg_real) != 0) {
                free(buf);
                return NULL;
            }
        }
    }
    if (home && home[0] != '\0') {
        if (agent_append_home_variants(&buf, &len, &cap, "literal", home, real_home, ".local/share/opencode/auth.json") != 0) {
            free(buf);
            return NULL;
        }
    }
    if (agent_append_sbpl_str(&buf, &len, &cap, ")\n") != 0) {
        free(buf);
        return NULL;
    }

    // Block connecting to user Unix domain sockets (including Splatter's control.sock) while
    // keeping macOS system daemon sockets under /private/var/run (DNS/mDNSResponder) working.
    if (agent_append_sbpl_str(&buf, &len, &cap,
                              "(deny network-outbound (remote unix-socket))\n"
                              "(allow network-outbound (remote unix-socket (subpath \"/private/var/run\")))\n"
                              "(allow network-outbound (remote unix-socket (subpath \"/var/run\")))\n") != 0) {
        free(buf);
        return NULL;
    }

    // Block reading sensitive credential stores and Splatter private config/state/storage.
    if (home && home[0] != '\0') {
        const char *deny_read_dirs[] = {
            ".ssh",
            ".aws",
            ".gnupg",
            ".kube",
            "Library/Keychains",
            ".config/splatter",
            ".local/share/splatter",
            NULL
        };
        const char *deny_read_files[] = {
            ".netrc",
            NULL
        };
        if (agent_append_sbpl_str(&buf, &len, &cap, "(deny file-read*") != 0) {
            free(buf);
            return NULL;
        }
        for (int i = 0; deny_read_dirs[i]; i++) {
            if (agent_append_home_variants(&buf, &len, &cap, "subpath", home, real_home, deny_read_dirs[i]) != 0) {
                free(buf);
                return NULL;
            }
        }
        for (int i = 0; deny_read_files[i]; i++) {
            if (agent_append_home_variants(&buf, &len, &cap, "literal", home, real_home, deny_read_files[i]) != 0) {
                free(buf);
                return NULL;
            }
        }
        if (agent_append_sbpl_str(&buf, &len, &cap, ")\n") != 0) {
            free(buf);
            return NULL;
        }
        // Re-allow reading the isolated stage_dir (which lives under ~/.config/splatter/.staging).
        if (agent_append_sbpl_str(&buf, &len, &cap, "(allow file-read*") != 0 ||
            agent_append_sbpl_subpath(&buf, &len, &cap, stage_dir) != 0) {
            free(buf);
            return NULL;
        }
        if (real_stage && real_stage[0] != '\0' && strcmp(real_stage, stage_dir) != 0) {
            if (agent_append_sbpl_subpath(&buf, &len, &cap, real_stage) != 0) {
                free(buf);
                return NULL;
            }
        }
        if (agent_append_sbpl_str(&buf, &len, &cap, ")\n") != 0) {
            free(buf);
            return NULL;
        }
    }

    return buf;
}

// Ask may run any command, so keep those commands away from what can approve a plugin: Splatter's own
// data, its config (agent_cmd is a program Splatter starts), and its control socket.
static char *agent_build_ask_profile(void) {
    const char *home = getenv("HOME");
    if (!home || home[0] == '\0') return NULL;
    char real_home[PATH_MAX];
    if (!realpath(home, real_home)) real_home[0] = '\0';

    char *buf = NULL;
    size_t len = 0;
    size_t cap = 0;
    int bad = agent_append_sbpl_str(&buf, &len, &cap, "(version 1)\n(allow default)\n(deny file-write*");
    bad |= agent_append_home_variants(&buf, &len, &cap, "subpath", home, real_home, ".local/share/splatter");
    bad |= agent_append_home_variants(&buf, &len, &cap, "literal", home, real_home, ".config/splatter/config.toml");
    // Moving a parent folder aside would put a fresh one in its place.
    bad |= agent_append_sbpl_str(&buf, &len, &cap, ")\n(deny file-write-unlink");
    const char *parents[] = {".local", ".local/share", ".config", ".config/splatter", NULL};
    for (int i = 0; parents[i]; i++) {
        bad |= agent_append_home_variants(&buf, &len, &cap, "literal", home, real_home, parents[i]);
    }
    // The shared OpenCode service runs outside this sandbox, and this file is the way in to it.
    bad |= agent_append_sbpl_str(&buf, &len, &cap, ")\n(deny file-read*");
    bad |= agent_append_home_variants(&buf, &len, &cap, "literal", home, real_home, ".local/state/opencode/service.json");
    bad |= agent_append_sbpl_str(&buf, &len, &cap, ")\n(deny network-outbound (remote unix-socket");
    bad |= agent_append_home_variants(&buf, &len, &cap, "path-literal", home, real_home, ".local/share/splatter/control.sock");
    bad |= agent_append_sbpl_str(&buf, &len, &cap, "))\n");
    const char *sock = getenv("SPLATTER_CTL_SOCK");
    if (sock && sock[0] != '\0') {
        char real_sock[PATH_MAX];
        bad |= agent_append_sbpl_str(&buf, &len, &cap, "(deny network-outbound (remote unix-socket");
        bad |= agent_append_sbpl_path_expr(&buf, &len, &cap, "path-literal", sock);
        if (realpath(sock, real_sock)) {
            bad |= agent_append_sbpl_path_expr(&buf, &len, &cap, "path-literal", real_sock);
        }
        bad |= agent_append_sbpl_str(&buf, &len, &cap, "))\n");
    }
    if (bad) {
        free(buf);
        return NULL;
    }
    return buf;
}

static int32_t agent_start_common(
    const uint8_t *cmd_ptr, size_t cmd_len,
    const uint8_t *model_ptr, size_t model_len,
    const uint8_t *cwd_ptr, size_t cwd_len,
    const uint8_t *prompt_ptr, size_t prompt_len,
    int isolated
) {
    if (!prompt_ptr || prompt_len == 0) return -1;

    char *cmd = agent_copy_str(cmd_ptr, cmd_len);
    char resolved[PATH_MAX];
    if (agent_resolve_bin(cmd, resolved) != 0) {
        free(cmd);
        return -2;
    }
    free(cmd);

    char *bin = strdup(resolved);
    char *model = agent_copy_str(model_ptr, model_len);
    char *cwd = agent_copy_str(cwd_ptr, cwd_len);
    char *prompt = agent_copy_str(prompt_ptr, prompt_len);
    char *profile = NULL;

    if (!bin || !model || !cwd || !prompt) {
        free(bin);
        free(model);
        free(cwd);
        free(prompt);
        return -1;
    }

    if (isolated) {
        struct stat st;
        if (cwd[0] == '\0' || stat(cwd, &st) != 0 || !S_ISDIR(st.st_mode) ||
            !agent_is_exec("/usr/bin/sandbox-exec")) {
            free(bin);
            free(model);
            free(cwd);
            free(prompt);
            return -1;
        }
        char real_stage[PATH_MAX];
        const char *stage_eff = realpath(cwd, real_stage) ? real_stage : cwd;
        if (agent_write_deny_opencode_json(stage_eff) != 0) {
            free(bin);
            free(model);
            free(cwd);
            free(prompt);
            return -1;
        }
        profile = agent_build_sandbox_profile(cwd, stage_eff);
        if (!profile) {
            free(bin);
            free(model);
            free(cwd);
            free(prompt);
            return -1;
        }
    } else {
        profile = agent_is_exec("/usr/bin/sandbox-exec") ? agent_build_ask_profile() : NULL;
        if (!profile) {
            free(bin);
            free(model);
            free(cwd);
            free(prompt);
            return -1;
        }
    }

    if (!g_agent_queue) {
        if (pipe(g_agent_ready) != 0) {
            free(bin);
            free(model);
            free(cwd);
            free(prompt);
            free(profile);
            return -1;
        }
        (void)fcntl(g_agent_ready[0], F_SETFD, FD_CLOEXEC);
        (void)fcntl(g_agent_ready[1], F_SETFD, FD_CLOEXEC);
        g_agent_queue = dispatch_queue_create("org.blood-lang.splatter.agent", DISPATCH_QUEUE_SERIAL);
    }

    pthread_mutex_lock(&g_agent_mutex);
    g_agent_gen += 1;
    uint64_t my_gen = g_agent_gen;
    free(g_agent_live_bytes);
    g_agent_live_bytes = NULL;
    g_agent_live_len = 0;
    agent_kill_active_locked();
    pthread_mutex_unlock(&g_agent_mutex);

    dispatch_async(g_agent_queue, ^{
        AgentReply reply = {0};
        reply.gen = my_gen;
        reply.exit_code = -1;

        pthread_mutex_lock(&g_agent_mutex);
        int cancelled_early = (g_agent_gen != my_gen);
        pthread_mutex_unlock(&g_agent_mutex);
        if (cancelled_early) goto cleanup;

        int out_pipe[2];
        if (pipe(out_pipe) != 0) goto finish;
        (void)fcntl(out_pipe[0], F_SETFD, FD_CLOEXEC);
        (void)fcntl(out_pipe[0], F_SETFL, O_NONBLOCK);

        posix_spawn_file_actions_t io;
        posix_spawnattr_t attr;
        if (posix_spawn_file_actions_init(&io) != 0) {
            close(out_pipe[0]);
            close(out_pipe[1]);
            goto finish;
        }
        if (posix_spawnattr_init(&attr) != 0) {
            posix_spawn_file_actions_destroy(&io);
            close(out_pipe[0]);
            close(out_pipe[1]);
            goto finish;
        }

        // Put opencode in its own process group so cancel terminates its child tools cleanly.
        short flags = POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP;
        (void)posix_spawnattr_setflags(&attr, flags);
        (void)posix_spawnattr_setpgroup(&attr, 0);
        // A child shares the app's macOS permissions unless it is disowned, and with Accessibility it
        // could click Approve itself. The call isn't in the SDK headers.
        int (*disown)(posix_spawnattr_t *, int) = dlsym(RTLD_DEFAULT, "responsibility_spawnattrs_setdisclaim");
        if (disown) (void)disown(&attr, 1);
        (void)posix_spawn_file_actions_addopen(&io, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
        (void)posix_spawn_file_actions_adddup2(&io, out_pipe[1], STDOUT_FILENO);
        // opencode logs its tool calls to stderr. Keep them out of the answer, for use if it fails.
        FILE *log = tmpfile();
        if (log) (void)posix_spawn_file_actions_adddup2(&io, fileno(log), STDERR_FILENO);
        else (void)posix_spawn_file_actions_addopen(&io, STDERR_FILENO, "/dev/null", O_WRONLY, 0);

        if (cwd[0] != '\0') {
            struct stat st;
            if (stat(cwd, &st) == 0 && S_ISDIR(st.st_mode)) {
                (void)posix_spawn_file_actions_addchdir_np(&io, cwd);
            }
        }

        char *argv[16];
        int argc = 0;
        const char *spawn_path = "/usr/bin/sandbox-exec";
        argv[argc++] = "/usr/bin/sandbox-exec";
        argv[argc++] = "-p";
        argv[argc++] = profile;
        argv[argc++] = "--";
        argv[argc++] = bin;
        argv[argc++] = "run";
        // Without this the work happens in the shared OpenCode service, which the sandbox can't reach.
        argv[argc++] = "--standalone";
        if (!isolated) argv[argc++] = "--auto";
        argv[argc++] = "--format";
        argv[argc++] = "default";
        argv[argc++] = "--archived";
        if (model[0] != '\0') {
            argv[argc++] = "--model";
            argv[argc++] = model;
        }
        argv[argc++] = prompt;
        argv[argc] = NULL;

        char **envp = agent_build_env();
        pid_t pid = -1;
        int spawn_rc = posix_spawn(&pid, spawn_path, &io, &attr, argv, envp ? envp : environ);
        agent_free_env(envp);
        posix_spawnattr_destroy(&attr);
        posix_spawn_file_actions_destroy(&io);
        close(out_pipe[1]);

        if (spawn_rc != 0) {
            close(out_pipe[0]);
            if (log) fclose(log);
            const char *msg = "failed to launch opencode";
            reply.len = strlen(msg);
            reply.bytes = malloc(reply.len);
            if (reply.bytes) memcpy(reply.bytes, msg, reply.len);
            goto finish;
        }

        pthread_mutex_lock(&g_agent_mutex);
        g_agent_pid = pid;
        if (g_agent_gen != my_gen) {
            kill(-pid, SIGTERM);
        }
        pthread_mutex_unlock(&g_agent_mutex);

        size_t cap = 4096;
        reply.bytes = malloc(cap);
        int64_t end_ms = agent_now_ms() + AGENT_DEADLINE_MS;
        int timed_out = 0;

        for (;;) {
            pthread_mutex_lock(&g_agent_mutex);
            int stale = (g_agent_gen != my_gen);
            pthread_mutex_unlock(&g_agent_mutex);
            if (stale) {
                kill(-pid, SIGKILL);
                break;
            }
            int64_t left = end_ms - agent_now_ms();
            if (left <= 0) {
                timed_out = 1;
                kill(-pid, SIGKILL);
                break;
            }
            struct pollfd pfd = {out_pipe[0], POLLIN, 0};
            int wait_ms = left > 250 ? 250 : (int)left;
            int n = poll(&pfd, 1, wait_ms);
            if (n < 0 && errno == EINTR) continue;
            if (n > 0 && (pfd.revents & (POLLIN | POLLHUP))) {
                uint8_t chunk[4096];
                ssize_t got = read(out_pipe[0], chunk, sizeof(chunk));
                if (got > 0 && reply.bytes && reply.len < AGENT_MAX_OUTPUT) {
                    size_t take = (size_t)got;
                    if (reply.len + take > AGENT_MAX_OUTPUT) {
                        take = AGENT_MAX_OUTPUT - reply.len;
                    }
                    if (reply.len + take > cap) {
                        while (cap < reply.len + take) cap *= 2;
                        if (cap > AGENT_MAX_OUTPUT) cap = AGENT_MAX_OUTPUT;
                        uint8_t *grown = realloc(reply.bytes, cap);
                        if (grown) reply.bytes = grown;
                    }
                    if (reply.bytes && reply.len + take <= cap) {
                        memcpy(reply.bytes + reply.len, chunk, take);
                        reply.len += take;
                        uint8_t *snap = malloc(reply.len);
                        if (snap) {
                            memcpy(snap, reply.bytes, reply.len);
                            size_t clean_len = agent_strip_ansi(snap, reply.len);
                            pthread_mutex_lock(&g_agent_mutex);
                            if (g_agent_gen == my_gen) {
                                free(g_agent_live_bytes);
                                g_agent_live_bytes = snap;
                                g_agent_live_len = clean_len;
                                snap = NULL;
                            }
                            pthread_mutex_unlock(&g_agent_mutex);
                            free(snap);
                        }
                    }
                } else if (got == 0) {
                    break;
                }
            }
        }
        close(out_pipe[0]);

        int status = 0;
        while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}

        pthread_mutex_lock(&g_agent_mutex);
        if (g_agent_pid == pid) g_agent_pid = -1;
        pthread_mutex_unlock(&g_agent_mutex);

        if (timed_out) {
            reply.exit_code = 124;
            free(reply.bytes);
            const char *msg = "opencode timed out after 10 minutes";
            reply.len = strlen(msg);
            reply.bytes = malloc(reply.len);
            if (reply.bytes) memcpy(reply.bytes, msg, reply.len);
        } else if (WIFEXITED(status)) {
            reply.exit_code = WEXITSTATUS(status);
        } else {
            reply.exit_code = -1;
        }
        if (log && !timed_out && reply.exit_code != 0) {
            uint8_t tail[8192];
            if (fseek(log, -(long)sizeof(tail), SEEK_END) != 0) rewind(log);
            size_t got = fread(tail, 1, sizeof(tail), log);
            uint8_t *grown = realloc(reply.bytes, reply.len + got + 1);
            if (grown) {
                if (reply.len > 0) grown[reply.len++] = '\n';
                memcpy(grown + reply.len, tail, got);
                reply.bytes = grown;
                reply.len += got;
            }
        }
        if (log) fclose(log);

        if (reply.bytes && reply.len > 0) {
            reply.len = agent_strip_ansi(reply.bytes, reply.len);
        }

    finish:
        pthread_mutex_lock(&g_agent_mutex);
        int still_current = (g_agent_gen == my_gen);
        if (still_current) {
            free(g_agent_live_bytes);
            g_agent_live_bytes = NULL;
            g_agent_live_len = 0;
        }
        pthread_mutex_unlock(&g_agent_mutex);

        if (still_current && g_agent_ready[1] >= 0) {
            ssize_t wn;
            do { wn = write(g_agent_ready[1], &reply, sizeof(reply)); } while (wn < 0 && errno == EINTR);
            if (wn != sizeof(reply)) free(reply.bytes);
        } else {
            free(reply.bytes);
        }

    cleanup:
        free(bin);
        free(model);
        free(cwd);
        free(prompt);
        free(profile);
    });

    return g_agent_ready[0];
}

int32_t splatter_mac_agent_start(
    const uint8_t *cmd_ptr, size_t cmd_len,
    const uint8_t *model_ptr, size_t model_len,
    const uint8_t *cwd_ptr, size_t cwd_len,
    const uint8_t *prompt_ptr, size_t prompt_len
) {
    return agent_start_common(cmd_ptr, cmd_len, model_ptr, model_len, cwd_ptr, cwd_len, prompt_ptr, prompt_len, 0);
}

int32_t splatter_mac_agent_start_isolated(
    const uint8_t *cmd_ptr, size_t cmd_len,
    const uint8_t *model_ptr, size_t model_len,
    const uint8_t *stage_dir, size_t stage_len,
    const uint8_t *prompt_ptr, size_t prompt_len
) {
    return agent_start_common(cmd_ptr, cmd_len, model_ptr, model_len, stage_dir, stage_len, prompt_ptr, prompt_len, 1);
}

int32_t splatter_mac_agent_poll(void) {
    if (g_agent_has_received) return 1;
    if (g_agent_ready[0] < 0) return 0;
    for (;;) {
        struct pollfd pfd = {g_agent_ready[0], POLLIN, 0};
        if (poll(&pfd, 1, 0) <= 0) return 0;
        AgentReply next = {0};
        ssize_t n;
        do { n = read(g_agent_ready[0], &next, sizeof(next)); } while (n < 0 && errno == EINTR);
        if (n != sizeof(next)) {
            free(next.bytes);
            return 0;
        }
        pthread_mutex_lock(&g_agent_mutex);
        int current = (next.gen == g_agent_gen);
        pthread_mutex_unlock(&g_agent_mutex);
        if (!current) {
            free(next.bytes);
            continue;
        }
        g_agent_received = next;
        g_agent_has_received = 1;
        return 1;
    }
}

int32_t splatter_mac_agent_status(void) {
    return g_agent_has_received ? g_agent_received.exit_code : -1;
}

int64_t splatter_mac_agent_size(void) {
    return g_agent_has_received ? (int64_t)g_agent_received.len : 0;
}

int32_t splatter_mac_agent_take(uint8_t *dst, size_t len) {
    int ok = g_agent_has_received && len == g_agent_received.len;
    if (ok && len > 0 && g_agent_received.bytes) {
        memcpy(dst, g_agent_received.bytes, len);
    }
    free(g_agent_received.bytes);
    g_agent_received = (AgentReply){0};
    g_agent_has_received = 0;
    return ok;
}

int64_t splatter_mac_agent_partial(uint8_t *dst, size_t cap) {
    if (!dst || cap == 0) return -1;
    pthread_mutex_lock(&g_agent_mutex);
    if (!g_agent_live_bytes || g_agent_live_len == 0) {
        pthread_mutex_unlock(&g_agent_mutex);
        return 0;
    }
    if (g_agent_live_len > cap) {
        pthread_mutex_unlock(&g_agent_mutex);
        return -4;
    }
    size_t len = g_agent_live_len;
    memcpy(dst, g_agent_live_bytes, len);
    pthread_mutex_unlock(&g_agent_mutex);
    return (int64_t)len;
}

enum { MODELS_MAX = 4 * 1024 * 1024, MODELS_DEADLINE_MS = 15 * 1000 };

static int g_models_ready[2] = {-1, -1};
static int g_models_busy = 0;
static AgentReply g_models = {0};

// Runs `bin api GET path` and appends its stdout to `out`. Returns 0 when it exits cleanly.
static int models_fetch(char *bin, char *path, AgentReply *out) {
    int io_pipe[2];
    if (pipe(io_pipe) != 0) return -1;
    posix_spawn_file_actions_t io;
    posix_spawnattr_t attr;
    (void)posix_spawn_file_actions_init(&io);
    (void)posix_spawnattr_init(&attr);
    (void)posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT);
    (void)posix_spawn_file_actions_addopen(&io, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    (void)posix_spawn_file_actions_adddup2(&io, io_pipe[1], STDOUT_FILENO);
    (void)posix_spawn_file_actions_addopen(&io, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    char *argv[] = {bin, "api", "GET", path, NULL};
    char **envp = agent_build_env();
    pid_t pid = -1;
    int rc = posix_spawn(&pid, bin, &io, &attr, argv, envp ? envp : environ);
    agent_free_env(envp);
    posix_spawnattr_destroy(&attr);
    posix_spawn_file_actions_destroy(&io);
    close(io_pipe[1]);
    if (rc != 0) {
        close(io_pipe[0]);
        return -1;
    }
    int ok = 0;
    int64_t end_ms = agent_now_ms() + MODELS_DEADLINE_MS;
    for (;;) {
        int64_t left = end_ms - agent_now_ms();
        struct pollfd pfd = {io_pipe[0], POLLIN, 0};
        int n = left > 0 ? poll(&pfd, 1, (int)left) : 0;
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) break;
        uint8_t chunk[16384];
        ssize_t got = read(io_pipe[0], chunk, sizeof(chunk));
        if (got < 0 && errno == EINTR) continue;
        if (got == 0) ok = 1;
        if (got <= 0 || out->len + (size_t)got > MODELS_MAX) break;
        uint8_t *grown = realloc(out->bytes, out->len + (size_t)got);
        if (!grown) break;
        memcpy(grown + out->len, chunk, (size_t)got);
        out->bytes = grown;
        out->len += (size_t)got;
    }
    close(io_pipe[0]);
    if (!ok) kill(pid, SIGKILL);
    int status = 0;
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
    return ok && WIFEXITED(status) && WEXITSTATUS(status) == 0 ? 0 : -1;
}

// Call from the main thread. One fetch runs at a time; its fd becomes readable when it is done.
int32_t splatter_mac_models_start(const uint8_t *cmd_ptr, size_t cmd_len) {
    if (g_models_busy) return g_models_ready[0];
    char *cmd = agent_copy_str(cmd_ptr, cmd_len);
    char resolved[PATH_MAX];
    int found = agent_resolve_bin(cmd, resolved) == 0;
    free(cmd);
    if (!found) return -2;
    if (g_models_ready[0] < 0) {
        if (pipe(g_models_ready) != 0) return -1;
        (void)fcntl(g_models_ready[0], F_SETFD, FD_CLOEXEC);
        (void)fcntl(g_models_ready[1], F_SETFD, FD_CLOEXEC);
    }
    char *bin = strdup(resolved);
    if (!bin) return -1;
    g_models_busy = 1;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        AgentReply reply = {0};
        if (models_fetch(bin, "/api/model/default", &reply) != 0 || models_fetch(bin, "/api/model", &reply) != 0) {
            free(reply.bytes);
            reply = (AgentReply){0};
        }
        free(bin);
        ssize_t wn;
        do { wn = write(g_models_ready[1], &reply, sizeof(reply)); } while (wn < 0 && errno == EINTR);
        if (wn != sizeof(reply)) free(reply.bytes);
    });
    return g_models_ready[0];
}

int64_t splatter_mac_models_size(void) {
    if (g_models_ready[0] < 0) return 0;
    struct pollfd pfd = {g_models_ready[0], POLLIN, 0};
    if (poll(&pfd, 1, 0) > 0) {
        AgentReply next = {0};
        ssize_t n;
        do { n = read(g_models_ready[0], &next, sizeof(next)); } while (n < 0 && errno == EINTR);
        g_models_busy = 0;
        free(g_models.bytes);
        g_models = n == sizeof(next) ? next : (AgentReply){0};
    }
    return (int64_t)g_models.len;
}

int32_t splatter_mac_models_take(uint8_t *dst, size_t len) {
    int ok = g_models.bytes && len == g_models.len;
    if (ok) memcpy(dst, g_models.bytes, len);
    free(g_models.bytes);
    g_models = (AgentReply){0};
    return ok;
}

enum {
    OC_MAX_OUTPUT = 4 * 1024 * 1024,
    OC_API_DEADLINE_MS = 30 * 1000,
    OC_INSTALL_DEADLINE_MS = 240 * 1000
};

typedef struct {
    uint8_t *bytes;
    size_t len;
    int32_t exit_code;
    int32_t tag;
} OcReply;

static dispatch_queue_t g_oc_queue = NULL;
static int g_oc_ready[2] = {-1, -1};
static OcReply g_oc_received = {0};
static int g_oc_has_received = 0;

static int oc_ensure_queue(void) {
    if (g_oc_queue) return 0;
    if (pipe(g_oc_ready) != 0) return -1;
    (void)fcntl(g_oc_ready[0], F_SETFD, FD_CLOEXEC);
    (void)fcntl(g_oc_ready[1], F_SETFD, FD_CLOEXEC);
    g_oc_queue = dispatch_queue_create("org.blood-lang.splatter.opencode", DISPATCH_QUEUE_SERIAL);
    return 0;
}

static OcReply oc_run_argv(int32_t tag, char *bin, char **argv, int64_t deadline_ms) {
    OcReply reply = {0};
    reply.tag = tag;
    reply.exit_code = -1;

    int out_pipe[2];
    if (pipe(out_pipe) != 0) return reply;
    (void)fcntl(out_pipe[0], F_SETFD, FD_CLOEXEC);
    (void)fcntl(out_pipe[0], F_SETFL, O_NONBLOCK);

    posix_spawn_file_actions_t io;
    posix_spawnattr_t attr;
    if (posix_spawn_file_actions_init(&io) != 0) {
        close(out_pipe[0]);
        close(out_pipe[1]);
        return reply;
    }
    if (posix_spawnattr_init(&attr) != 0) {
        posix_spawn_file_actions_destroy(&io);
        close(out_pipe[0]);
        close(out_pipe[1]);
        return reply;
    }

    (void)posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP);
    (void)posix_spawnattr_setpgroup(&attr, 0);
    (void)posix_spawn_file_actions_addopen(&io, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    (void)posix_spawn_file_actions_adddup2(&io, out_pipe[1], STDOUT_FILENO);
    FILE *err_log = tmpfile();
    if (err_log) (void)posix_spawn_file_actions_adddup2(&io, fileno(err_log), STDERR_FILENO);
    else (void)posix_spawn_file_actions_addopen(&io, STDERR_FILENO, "/dev/null", O_WRONLY, 0);

    char **envp = agent_build_env();
    pid_t pid = -1;
    int rc = posix_spawn(&pid, bin, &io, &attr, argv, envp ? envp : environ);
    agent_free_env(envp);
    posix_spawnattr_destroy(&attr);
    posix_spawn_file_actions_destroy(&io);
    close(out_pipe[1]);

    if (rc != 0) {
        close(out_pipe[0]);
        if (err_log) fclose(err_log);
        return reply;
    }

    size_t cap = 8192;
    reply.bytes = malloc(cap);
    int64_t end_ms = agent_now_ms() + deadline_ms;
    int timed_out = 0;

    for (;;) {
        int64_t left = end_ms - agent_now_ms();
        if (left <= 0) {
            timed_out = 1;
            kill(-pid, SIGKILL);
            break;
        }
        struct pollfd pfd = {out_pipe[0], POLLIN, 0};
        int wait_ms = left > 250 ? 250 : (int)left;
        int n = poll(&pfd, 1, wait_ms);
        if (n < 0 && errno == EINTR) continue;
        if (n > 0 && (pfd.revents & (POLLIN | POLLHUP))) {
            uint8_t chunk[8192];
            ssize_t got = read(out_pipe[0], chunk, sizeof(chunk));
            if (got > 0 && reply.bytes && reply.len < OC_MAX_OUTPUT) {
                size_t take = (size_t)got;
                if (reply.len + take > OC_MAX_OUTPUT) take = OC_MAX_OUTPUT - reply.len;
                if (reply.len + take > cap) {
                    while (cap < reply.len + take) cap *= 2;
                    if (cap > OC_MAX_OUTPUT) cap = OC_MAX_OUTPUT;
                    uint8_t *grown = realloc(reply.bytes, cap);
                    if (grown) reply.bytes = grown;
                }
                if (reply.bytes && reply.len + take <= cap) {
                    memcpy(reply.bytes + reply.len, chunk, take);
                    reply.len += take;
                }
            } else if (got == 0) {
                break;
            }
        }
    }
    close(out_pipe[0]);

    int status = 0;
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
    if (timed_out) {
        reply.exit_code = 124;
    } else if (WIFEXITED(status)) {
        reply.exit_code = WEXITSTATUS(status);
    }

    if (err_log && reply.exit_code != 0) {
        uint8_t tail[4096];
        if (fseek(err_log, -(long)sizeof(tail), SEEK_END) != 0) rewind(err_log);
        size_t got = fread(tail, 1, sizeof(tail), err_log);
        if (got > 0) {
            uint8_t *grown = realloc(reply.bytes, reply.len + got + 1);
            if (grown) {
                if (reply.len > 0) grown[reply.len++] = '\n';
                memcpy(grown + reply.len, tail, got);
                reply.bytes = grown;
                reply.len += got;
            }
        }
    }
    if (err_log) fclose(err_log);
    if (reply.bytes && reply.len > 0) {
        reply.len = agent_strip_ansi(reply.bytes, reply.len);
    }
    return reply;
}

int32_t splatter_mac_opencode_api(
    int32_t tag,
    const uint8_t *cmd_ptr, size_t cmd_len,
    const uint8_t *method_ptr, size_t method_len,
    const uint8_t *path_ptr, size_t path_len,
    const uint8_t *body_ptr, size_t body_len
) {
    char *cmd = agent_copy_str(cmd_ptr, cmd_len);
    char resolved[PATH_MAX];
    int found = agent_resolve_bin(cmd, resolved) == 0;
    free(cmd);
    if (!found) return -2;
    if (oc_ensure_queue() != 0) return -1;

    char *bin = strdup(resolved);
    char *method = agent_copy_str(method_ptr, method_len);
    char *path = agent_copy_str(path_ptr, path_len);
    char *body = agent_copy_str(body_ptr, body_len);
    if (!bin || !method || !path || !body) {
        free(bin);
        free(method);
        free(path);
        free(body);
        return -1;
    }

    dispatch_async(g_oc_queue, ^{
        char *argv[8];
        int argc = 0;
        argv[argc++] = bin;
        argv[argc++] = "api";
        argv[argc++] = method;
        argv[argc++] = path;
        if (body[0] != '\0') {
            argv[argc++] = "--data";
            argv[argc++] = body;
        }
        argv[argc] = NULL;

        OcReply reply = oc_run_argv(tag, bin, argv, OC_API_DEADLINE_MS);
        free(bin);
        free(method);
        free(path);
        free(body);

        ssize_t wn;
        do { wn = write(g_oc_ready[1], &reply, sizeof(reply)); } while (wn < 0 && errno == EINTR);
        if (wn != sizeof(reply)) free(reply.bytes);
    });
    return g_oc_ready[0];
}

int32_t splatter_mac_opencode_install(int32_t tag) {
    if (oc_ensure_queue() != 0) return -1;
    dispatch_async(g_oc_queue, ^{
        char *script = "curl -fsSL https://opencode.ai/install | bash -s -- --no-modify-path && \"$HOME/.opencode/bin/opencode\" service start";
        char *argv[] = {"/bin/bash", "-c", script, NULL};
        OcReply reply = oc_run_argv(tag, "/bin/bash", argv, OC_INSTALL_DEADLINE_MS);
        ssize_t wn;
        do { wn = write(g_oc_ready[1], &reply, sizeof(reply)); } while (wn < 0 && errno == EINTR);
        if (wn != sizeof(reply)) free(reply.bytes);
    });
    return g_oc_ready[0];
}

int32_t splatter_mac_opencode_poll(void) {
    if (g_oc_has_received) return 1;
    if (g_oc_ready[0] < 0) return 0;
    struct pollfd pfd = {g_oc_ready[0], POLLIN, 0};
    if (poll(&pfd, 1, 0) <= 0) return 0;
    OcReply next = {0};
    ssize_t n;
    do { n = read(g_oc_ready[0], &next, sizeof(next)); } while (n < 0 && errno == EINTR);
    if (n != sizeof(next)) {
        free(next.bytes);
        return 0;
    }
    g_oc_received = next;
    g_oc_has_received = 1;
    return 1;
}

int32_t splatter_mac_opencode_tag(void) {
    return g_oc_has_received ? g_oc_received.tag : 0;
}

int32_t splatter_mac_opencode_status(void) {
    return g_oc_has_received ? g_oc_received.exit_code : -1;
}

int64_t splatter_mac_opencode_size(void) {
    return g_oc_has_received ? (int64_t)g_oc_received.len : 0;
}

int32_t splatter_mac_opencode_take(uint8_t *dst, size_t len) {
    int ok = g_oc_has_received && len == g_oc_received.len;
    if (ok && len > 0 && g_oc_received.bytes) {
        memcpy(dst, g_oc_received.bytes, len);
    }
    free(g_oc_received.bytes);
    g_oc_received = (OcReply){0};
    g_oc_has_received = 0;
    return ok;
}
