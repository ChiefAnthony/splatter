// Links the launcher's real bridge and checks the worker's lifecycle without a window.
// Run through scripts/verify-worker.sh, which places splatter-worker beside this binary.
#include <libproc.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

int32_t splatter_mac_worker_submit(const uint8_t *data, size_t len);
int64_t splatter_mac_worker_size(int32_t wait_ms);
int32_t splatter_mac_worker_take(uint8_t *dst, size_t len);

#define CHECK(ok, what) do { if (!(ok)) { printf("FAIL: %s\n", what); exit(1); } printf("ok: %s\n", what); } while (0)

static pid_t worker(void) {
    pid_t pids[8] = {0};
    return proc_listchildpids(getpid(), pids, sizeof(pids)) > 0 ? pids[0] : 0;
}

static double now(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1e6; }

// Returns the reply text, or NULL when the bridge reports a failed worker.
static char *ask(const char *plugin, const char *id, const char *storage, const char *job) {
    static char req[8192], out[65536];
    snprintf(req, sizeof(req),
        "{\"serial\":1,\"session\":1,\"storage_dir\":\"%s\",\"clipboard\":\"\",\"job\":%s,\"routes\":[{\"dir\":\"%s\","
        "\"manifest\":{\"id\":\"%s\",\"name\":\"T\",\"description\":\"\",\"entry\":\"index.ts\",\"keyword\":\"\",\"commands\":\"\","
        "\"timeout_ms\":80,\"max_heap_bytes\":8388608,\"caps\":{\"clipboard_read\":false,\"clipboard_write\":true,"
        "\"storage\":true,\"open_url\":true}}}]}", storage, job, plugin, id);
    if (splatter_mac_worker_submit((const uint8_t *)req, strlen(req)) < 0) return NULL;
    int64_t n = splatter_mac_worker_size(8000);
    if (n <= 0 || n >= (int64_t)sizeof(out)) return NULL;
    if (!splatter_mac_worker_take((uint8_t *)out, n)) return NULL;
    out[n] = 0;
    return out;
}

int main(int argc, char **argv) {
    if (argc != 4) return 2;
    const char *search = argv[1], *notes = argv[2], *store = argv[3];
    const char *gh = "{\"Search\":{\"query\":\"gh blood\"}}";
    char *r;

    CHECK(!worker(), "no worker before the first request");
    double t = now();
    r = ask(search, "quick-search", "", gh);
    CHECK(r && strstr(r, "github.com/search?q=blood"), "first request returns results");
    printf("    cold request: %.1f ms\n", now() - t);
    pid_t first = worker();
    t = now();
    for (int i = 0; i < 50; i++) if (!ask(search, "quick-search", "", gh)) CHECK(0, "warm request");
    printf("    warm request: %.2f ms mean of 50\n", (now() - t) / 50);
    CHECK(first && worker() == first, "later requests reuse the worker");

    r = ask(notes, "scratch-notes", store, "{\"Run\":{\"plugin_id\":\"scratch-notes\",\"action_id\":\"add\",\"payload\":\"kept\"}}");
    CHECK(r && strstr(r, "kept"), "plugin action runs");

    kill(first, SIGKILL);
    usleep(100000);
    r = ask(notes, "scratch-notes", store, "{\"Search\":{\"query\":\"note\"}}");
    CHECK(r && worker() && worker() != first, "a killed worker is replaced on the next request");
    CHECK(strstr(r, "kept"), "plugin storage survives the crash");

    pid_t hung = worker();
    kill(hung, SIGSTOP);
    t = now();
    CHECK(!ask(search, "quick-search", "", gh), "a hung worker reports failure");
    double took = now() - t;
    CHECK(took > 4500 && took < 6500 && worker() != hung, "a hung worker is killed at the 5 s deadline");
    CHECK(ask(search, "quick-search", "", gh), "requests work after a hang");

    t = now();
    while (worker() && now() - t < 40000) usleep(100000);
    took = now() - t;
    CHECK(!worker() && took > 25000, "an idle worker exits");
    printf("    idle exit: %.1f s\nPASS verify-worker\n", took / 1000);
}
